export type CampaignSim = {
  sim_slot_index?: number | null
  sim_batch_size?: number | null
}

export function validSimPlan(slot: unknown, size: unknown) {
  if (slot !== null && slot !== 0 && slot !== 1) return false
  return size === null || (slot !== null && typeof size === 'number' &&
    Number.isInteger(size) && size >= 1 && size <= 1_000_000)
}

export function simLabel({ sim_slot_index: slot, sim_batch_size: size }: CampaignSim) {
  if (slot == null) return 'SIM automatique'
  return size ? `SIM ${slot + 1} ⇄ SIM ${2 - slot} · ${size} SMS par série` : `SIM ${slot + 1}`
}

export function simSplit(total: number, slot: number, size: number) {
  const cycle = 2 * size
  const first = Math.floor(total / cycle) * size + Math.min(size, total % cycle)
  return slot === 0 ? [first, total - first] : [total - first, first]
}

export function messageSimLabel(token: string | null) {
  return token === 'slot:0' ? 'SIM 1' : token === 'slot:1' ? 'SIM 2' : token ?? '—'
}
