import assert from 'node:assert/strict'
import test from 'node:test'
import { validSimPlan, simSplit, simLabel, messageSimLabel } from '../src/lib/campaign-sim.ts'

test('Auto, SIM fixe et seuils doubles', () => {
  for (const slot of [null, 0, 1]) assert.ok(validSimPlan(slot, null))
  for (const size of [1, 10, 1_000_000]) assert.ok(validSimPlan(1, size))
  for (const size of [0, -1, 1.5, '1', true, 1_000_001, Infinity, NaN]) {
    assert.equal(validSimPlan(0, size), false)
  }
  for (const slot of [null, '0', 2, -1, false]) assert.equal(validSimPlan(slot, 10), false)
  assert.equal(simLabel({sim_slot_index: 1, sim_batch_size: 5}), 'SIM 2 ⇄ SIM 1 · 5 SMS par série')
  assert.equal(messageSimLabel('slot:0'), 'SIM 1')
  assert.equal(messageSimLabel('slot:1'), 'SIM 2')
})

test('Aperçu des séries complètes et partielles depuis chaque carte', () => {
  for (const first of [0, 1]) for (const size of [1, 3, 10, 31, 1000000]) {
    const actual = [0, 0]
    for (let i = 0; i < 150; ++i) {
      assert.deepEqual(simSplit(i, first, size), actual)
      actual[(first + Math.floor(i / size)) % 2]++
    }
  }
})
