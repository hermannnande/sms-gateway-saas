import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
const { PGlite } = await import(process.env.PGLITE_MODULE || '@electric-sql/pglite');
const migration = await readFile(new URL('../migrations/20261014120000_api_sms_priority.sql', import.meta.url), 'utf8');
const rotation = await readFile(new URL('../migrations/20261216000000_campaign_sim_rotation.sql', import.meta.url), 'utf8');
const reports = await readFile(new URL('../migrations/20260913000000_atomic_message_status.sql', import.meta.url), 'utf8');
const finalize = await readFile(new URL('../migrations/20260511000001_finalize_campaign_function.sql', import.meta.url), 'utf8');
const id = n => `00000000-0000-0000-0000-${String(n).padStart(12, '0')}`;

async function setup() {
  const db = new PGlite();
  await db.exec(`
    CREATE ROLE service_role; CREATE ROLE authenticated; CREATE ROLE anon;
    CREATE TABLE devices (id UUID PRIMARY KEY, org_id UUID, last_seen_at TIMESTAMPTZ, status TEXT);
    CREATE TABLE api_keys (id UUID PRIMARY KEY);
    INSERT INTO api_keys VALUES ('${id(99)}'), ('${id(98)}');
    CREATE TABLE campaigns (id UUID PRIMARY KEY, org_id UUID, name TEXT DEFAULT 'Test',
      status TEXT DEFAULT 'running', api_key_id UUID, device_id UUID, sim_slot_index INT,
      priority INT DEFAULT 0, created_at TIMESTAMPTZ DEFAULT now(), updated_at TIMESTAMPTZ,
      total_count INT DEFAULT 0, sent_count INT DEFAULT 0);
    CREATE TABLE messages (id UUID PRIMARY KEY, org_id UUID, campaign_id UUID,
      device_id UUID, status TEXT DEFAULT 'queued', try_count INT DEFAULT 0,
      last_error TEXT, sent_at TIMESTAMPTZ, to_phone_e164 TEXT DEFAULT '+33612345678',
      body_final TEXT DEFAULT 'Test', sim_subscription_id TEXT, created_at TIMESTAMPTZ DEFAULT now());
    CREATE TABLE optouts (org_id UUID, phone_e164 TEXT);
    INSERT INTO devices(id, org_id) VALUES ('${id(2)}','${id(1)}'), ('${id(3)}','${id(1)}'), ('${id(5)}','${id(4)}');
  `);
  await db.exec(finalize);
  await db.exec(reports);
  await db.exec(migration);
  await db.exec(migration);
  await db.exec(rotation);
  await db.exec(rotation);
  const campaign = async (n, { api = false, device = null, priority = 0, status = 'running', org = 1, slot = null } = {}) => {
    await db.query('INSERT INTO campaigns(id,org_id,api_key_id,device_id,priority,status,sim_slot_index) VALUES($1,$2,$3,$4,$5,$6,$7)',
      [id(n), id(org), api ? id(99) : null, device ? id(device) : null, priority, status, slot]);
  };
  const message = async (n, c, { status = 'queued', device = null, org = 1, phone = '+33612345678' } = {}) => {
    await db.query('INSERT INTO messages(id,campaign_id,org_id,status,device_id,to_phone_e164) VALUES($1,$2,$3,$4,$5,$6)',
      [id(n),id(c),id(org),status,device ? id(device) : null, phone]);
    await db.query('UPDATE campaigns SET total_count=total_count+1 WHERE id=$1', [id(c)]);
  };
  const claim = async (device = 2, org = 1, limit = 30) => (await db.query(
    'SELECT * FROM claim_messages_atomic($1,$2,$3,$4,$5)', [id(org),id(device),'subscription:7',limit,[]])).rows;
  const check = async (m, device = 2) => (await db.query('SELECT check_sms_dispatch($1,$2) AS decision', [id(device),id(m)])).rows[0].decision;
  const report = async (m, status = 'sent', device = 2) => (await db.query(
    'SELECT report_message_status($1,$2,$3,NULL) AS result', [id(device),id(m),status])).rows[0].result;
  // Exactly the existing Edge Function's recovery of this device's unstarted batch.
  const requeue = () => db.query("UPDATE messages SET status='queued',device_id=NULL,sim_subscription_id=NULL WHERE device_id=$1 AND status='sending' AND sent_at IS NULL", [id(2)]);
  return { db, campaign, message, claim, check, report, requeue };
}

test('API arrival preempts a claimed urgent campaign, retries first, then resumes without duplicates', async () => {
  const h = await setup();
  try {
    await h.campaign(10, { priority: 2, slot: 1 });
    for (const n of [11,12,13]) await h.message(n,10);
    assert.equal((await h.claim()).length,3);
    assert.equal((await h.check(11)).allowed,true);
    assert.equal((await h.report(11)).campaign.sent_count,1);
    await h.campaign(20, { api: true, device: 2, slot: 0 });
    await h.message(21,20); await h.message(22,20);
    assert.deepEqual(await h.check(12),{ allowed:false, reason:'api_priority' });
    assert.equal((await h.db.query('SELECT try_count FROM messages WHERE id=$1',[id(12)])).rows[0].try_count,0);
    await h.requeue();
    const apiBatch = await h.claim();
    assert.deepEqual(apiBatch.map(m=>m.id),[id(21),id(22)]);
    assert.ok(apiBatch.every(m=>m.sim_subscription_id==='slot:0'));
    assert.equal((await h.check(21)).allowed,true);
    assert.equal((await h.claim()).length,0,'in-flight API still blocks campaign');
    await h.report(21);
    assert.equal((await h.report(22,'failed')).status,'queued_retry');
    assert.deepEqual((await h.claim()).map(m=>m.id),[id(22)],'API retry stays ahead');
    await h.report(22);
    const resumed = await h.claim();
    assert.deepEqual(resumed.map(m=>m.id),[id(12),id(13)]);
    assert.ok(resumed.every(m=>m.sim_subscription_id==='slot:1'));
    assert.equal((await h.check(12)).allowed,true,'sending confirmation is enough; no delivery receipt needed');
    await h.report(12); const done = await h.report(13);
    assert.equal(done.campaign.sent_count,3); assert.equal(done.campaign.status,'done');
    assert.equal((await h.claim()).length,0);
  } finally { await h.db.close(); }
});

test('automatic preemption never resumes a manual pause or cancellation; failures eventually release priority', async () => {
  const h = await setup();
  try {
    await h.campaign(10); await h.message(11,10); await h.claim();
    await h.campaign(20,{api:true}); await h.message(21,20);
    assert.equal((await h.check(11)).reason,'api_priority');
    await h.db.query("UPDATE campaigns SET status='paused' WHERE id=$1",[id(10)]);
    await h.requeue(); await h.claim();
    for (let i=0;i<3;i++) { await h.report(21,'failed'); if (i<2) await h.claim(); }
    assert.equal((await h.claim()).length,0,'manual pause remains after API terminal failure');
    assert.equal((await h.db.query('SELECT status FROM campaigns WHERE id=$1',[id(10)])).rows[0].status,'paused');
    await h.db.query("UPDATE campaigns SET status='running' WHERE id=$1",[id(10)]);
    assert.equal((await h.claim())[0].id,id(11));
    await h.db.query("UPDATE campaigns SET status='canceled' WHERE id=$1",[id(10)]);
    assert.equal((await h.check(11)).reason,'message_inactive');
  } finally { await h.db.close(); }
});

test('priority is scoped to eligible device/org, ignores optouts and inactive API work', async () => {
  const h = await setup();
  try {
    await h.campaign(10); await h.message(11,10);
    await h.campaign(20,{api:true,device:3}); await h.message(21,20);
    await h.campaign(30,{api:true,org:4}); await h.message(31,30,{org:4});
    await h.campaign(40,{api:true,status:'paused'}); await h.message(41,40);
    await h.campaign(50,{api:true}); await h.message(51,50,{phone:'+33600000000'});
    await h.db.query('INSERT INTO optouts VALUES($1,$2)',[id(1),'+33600000000']);
    assert.deepEqual((await h.claim()).map(m=>m.id),[id(11)]);
    assert.equal((await h.check(11)).allowed,true);
    assert.equal((await h.check(11,3)).reason,'message_unavailable');
    assert.equal((await h.check(11,5)).reason,'message_unavailable');
    await assert.rejects(h.claim(5,1),/Appareil inaccessible/);
    assert.equal((await h.db.query('SELECT status FROM campaigns WHERE id=$1',[id(50)])).rows[0].status,'done');
    await h.campaign(60,{api:true}); await h.message(61,60,{status:'sending',device:3});
    assert.equal((await h.check(11)).allowed,true,'other phone already sending shared API');
    await h.message(62,60);
    assert.equal((await h.check(11)).reason,'api_priority','shared queued API can use this phone');
    await h.db.query("UPDATE campaigns SET status='canceled' WHERE id=$1",[id(60)]);
    assert.equal((await h.check(11)).allowed,true);
    await h.db.query('INSERT INTO optouts VALUES($1,$2)',[id(1),'+33612345678']);
    assert.equal((await h.check(11)).reason,'optout','new optout checked even after claim');
  } finally { await h.db.close(); }
});

test('API priority beats any manual priority while preserving API priorities and service-only access', async () => {
  const h = await setup();
  try {
    await h.campaign(10,{priority:999}); await h.message(11,10);
    await h.campaign(20,{api:true}); await h.message(21,20);
    await h.campaign(30,{api:true,priority:2}); await h.message(31,30);
    assert.deepEqual((await h.claim()).map(m=>m.id),[id(31),id(21)]);
    for (const sig of ['has_priority_api_messages(uuid,uuid)','check_sms_dispatch(uuid,uuid)','claim_messages_atomic(uuid,uuid,text,integer,text[])']) {
      const rights = (await h.db.query(`SELECT has_function_privilege('anon',$1,'EXECUTE') AS anon,
        has_function_privilege('authenticated',$1,'EXECUTE') AS client,
        has_function_privilege('service_role',$1,'EXECUTE') AS server`,[sig])).rows[0];
      assert.deepEqual(rights,{anon:false,client:false,server:true});
    }
  } finally { await h.db.close(); }
});

test('SIM rotation counts confirmed sends across failures, STOP, API priority and restart', async () => {
  const h = await setup();
  try {
    await h.campaign(10, { device: 2, slot: 1 });
    await h.db.query('UPDATE campaigns SET sim_batch_size=3');
    for (let i=11; i<=20; i++) await h.message(i,10);
    await h.message(9,10,{phone:'+33111111111'});
    await h.db.query("INSERT INTO optouts VALUES ($1,'+33111111111')",[id(1)]);
    const slots = async () => (await h.claim()).map(m=>m.sim_subscription_id);
    assert.deepEqual(await h.claim(3),[]);
    assert.deepEqual(await slots(),['slot:1','slot:1','slot:1']);
    assert.equal((await h.check(11)).requires_dual_sim,true);
    assert.deepEqual(await slots(),[], 'no second reservation during the block');
    await h.report(11);
    await h.report(11);
    await h.report(12,'failed');
    await h.campaign(30,{api:true, device:2, slot:0});
    await h.message(31,30);
    assert.equal((await h.check(13)).reason,'api_priority');
    await h.requeue();
    assert.deepEqual(await slots(),['slot:0']);
    await h.report(31);
    assert.deepEqual(await slots(),['slot:1','slot:1']);
    await h.report(12); await h.report(13);
    assert.deepEqual(await slots(),['slot:0','slot:0','slot:0']);
    await h.report(14);
    await h.db.query("UPDATE campaigns SET status='paused' WHERE id=$1",[id(10)]);
    await h.requeue();
    assert.deepEqual(await slots(),[]);
    await h.db.query("UPDATE campaigns SET status='running' WHERE id=$1",[id(10)]);
    assert.deepEqual(await slots(),['slot:0','slot:0']);
    await h.report(15); await h.report(16);
    assert.deepEqual(await slots(),['slot:1','slot:1','slot:1']);
    for(const i of [17,18,19]) await h.report(i);
    assert.deepEqual(await slots(),['slot:0']);
    assert.equal((await h.report(20)).campaign.sent_count,10);
  } finally { await h.db.close(); }
});

test('SIM rotation enforces valid settings, one-message blocks and independent campaigns', async () => {
  const h = await setup();
  try {
    await h.campaign(10,{device:2});
    const set = (slot, size) => h.db.query('UPDATE campaigns SET sim_slot_index=$1,sim_batch_size=$2 WHERE id=$3',[slot,size,id(10)]);
    for(const [slot,size] of [[null,1],[2,1],[0,0],[1,-1],[0,1000001]]) await assert.rejects(set(slot,size));
    await set(0,1);
    await h.campaign(20,{device:2,slot:1});
    await h.db.query('UPDATE campaigns SET sim_batch_size=5 WHERE id=$1',[id(20)]);
    await h.message(11,10); await h.message(12,20); await h.message(13,10);
    assert.deepEqual((await h.claim()).map(m=>m.sim_subscription_id),['slot:0','slot:1']);
    await h.report(11); await h.report(12);
    assert.deepEqual((await h.claim()).map(m=>m.sim_subscription_id),['slot:1']);
    await h.requeue();
    await h.db.query('UPDATE campaigns SET device_id=NULL');
    assert.deepEqual(await h.claim(3),[]);
  } finally { await h.db.close(); }
});

test('dual campaign yields to dual API across calls, including retries, then resumes the exact block', async () => {
  const h = await setup();
  try {
    const configure = async (n, key = 99, stream = 'orders') => {
      await h.campaign(n, { api:true, device:2, slot:1 });
      await h.db.query('UPDATE campaigns SET sim_batch_size=2,sim_rotation_id=$1,api_key_id=$2 WHERE id=$3',
        [stream,id(key),id(n)]);
      await h.message(n+1,n);
    };
    await h.campaign(10, {device:2, slot:0, priority:2});
    await h.db.query('UPDATE campaigns SET sim_batch_size=2');
    for (const n of [11,12,13]) await h.message(n,10);
    const slots = async () => (await h.claim()).map(m=>[m.id,m.sim_subscription_id]);
    assert.deepEqual(await slots(),[[id(11),'slot:0'],[id(12),'slot:0']]);
    await h.report(11);
    for(const c of [20,30,40]) await configure(c);
    assert.equal((await h.check(12)).reason,'api_priority');
    await h.requeue();
    assert.deepEqual(await slots(),[[id(21),'slot:1'],[id(31),'slot:1']]);
    assert.equal((await h.check(21)).is_api,true);
    assert.equal((await h.check(21)).requires_dual_sim,true);
    await h.report(21); await h.report(21);
    await h.report(31,'failed');
    assert.deepEqual(await slots(),[[id(31),'slot:1']]);
    await h.report(31);
    assert.deepEqual(await slots(),[[id(41),'slot:0']]);
    await h.report(41);
    await configure(50,98);
    await configure(60,99,'other');
    await configure(70,99,null);
    assert.deepEqual(await slots(),[[id(51),'slot:1'],[id(61),'slot:1'],[id(71),'slot:1']]);
    for (const n of [51,61,71]) await h.report(n);
    assert.deepEqual(await slots(),[[id(12),'slot:0']]);
    await h.report(12);
    assert.deepEqual(await slots(),[[id(13),'slot:1']]);
  } finally {await h.db.close();}
});
