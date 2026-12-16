import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import ts from 'typescript'
import * as sim from '../src/lib/campaign-sim.ts'
import * as variants from '../src/lib/message-variants.ts'

const source = await readFile(new URL('../src/app/api/v1/sms/route.ts', import.meta.url), 'utf8')
const compiled = ts.transpileModule(source, {compilerOptions: {module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022}}).outputText

function harness() {
  const campaigns = []
  const service = {
    rpc: async () => ({data:{}}),
    from(table) {
      return {
        data: [], select() {return this}, eq(k,v) {this[k]=v;return this}, gte() {return this},
        maybeSingle() {return {data: this.id==='phone' && this.org_id==='org' ? {id:'phone'} : null}},
        insert(row) {if (table==='campaigns') campaigns.push(row); return this},
        single() {return {data:{id:'campaign'}}},
      }
    },
  }
  const modules = {
    'next/server': {NextResponse:Response},
    '@/lib/api-keys': {verifyApiKey: async () => ({orgId:'org',keyId:'key',userId:'user'})},
    '@/lib/supabase/service': {createServiceClient:()=>service},
    '@/lib/smart-phone': {smartParsePhone:p=>p},
    '@/lib/message-variants':variants,
    '@/lib/campaign-sim':sim,
  }
  const api = {}
  new Function('require','exports',compiled)(name=>modules[name],api)
  return {campaigns,send:body=>api.POST(new Request('https://example.test/api/v1/sms',{
    method:'POST',body:JSON.stringify({to:['a','b','c'],message:'Test',...body}),
  }))}
}
test('API publique : mode auto, fixe, alternance et compteur partagé', async () => {
  const {campaigns,send} = harness()
  for(const body of [{},{sim_slot:1},{device_id:'phone',sim_batch_size:3},
      {device_id:'phone',sim_batch_size:3,sim_batch_max:8,sim_rotation_id:'a'},
      {device_id:'phone',sim_slot:1,sim_batch_size:2,sim_rotation_id:'orders',to:'a'}]) {
    const response = await send(body)
    assert.equal(response.status,200)
    const data = await response.json()
    const row = campaigns.at(-1)
    assert.equal(row.sim_slot_index,body.sim_slot ?? (body.sim_batch_size ? 0 : null))
    assert.equal(row.sim_batch_size,body.sim_batch_size ?? null)
    assert.equal(row.sim_rotation_id,body.sim_rotation_id ?? null)
    assert.equal(row.sim_batch_max,body.sim_batch_max ?? null)
    assert.equal(data.sim_batch_max,row.sim_batch_max)
    assert.equal(row.api_key_id,'key')
    assert.equal(data.sim_slot,row.sim_slot_index)
    assert.equal(data.sim_batch_size,row.sim_batch_size)
  }
})
test('API publique : une erreur de routage ne crée aucun envoi', async () => {
  const {campaigns,send} = harness()
  for(const body of [{sim_batch_max:5,device_id:'phone'},
    ...[0,3,2,3.5,'8',1000001].map(sim_batch_max=>({sim_batch_size:3,sim_batch_max,device_id:'phone'})),
    {sim_slot:2},{sim_slot:'0'},{sim_batch_size:0},{sim_rotation_id:'orders'},
    {sim_batch_size:1,device_id:'phone',sim_rotation_id:'bad id'},{sim_batch_size:1}]) {
    assert.equal((await send(body)).status,400)
  }
  assert.equal((await send({sim_batch_size:1,device_id:'other'})).status,404)
  assert.equal(campaigns.length,0)
})
