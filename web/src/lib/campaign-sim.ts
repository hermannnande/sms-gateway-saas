export type CampaignSim = {
  sim_slot_index?: number | null
  sim_batch_size?: number | null
  sim_batch_max?: number | null
}

export function validSimPlan(slot: unknown, size: unknown, max: unknown = null) {
  if (slot !== null && slot !== 0 && slot !== 1) return false
  if (max !== null && (typeof size !== 'number' || typeof max !== 'number' ||
      !Number.isInteger(max) || max <= size || max > 1_000_000)) return false
  return size === null || (slot !== null && typeof size === 'number' &&
    Number.isInteger(size) && size >= 1 && size <= 1_000_000)
}

export function simLabel({ sim_slot_index: slot, sim_batch_size: size, sim_batch_max: max }: CampaignSim) {
  if (slot == null) return 'SIM automatique'
  if (max) return `SIM ${slot + 1} ⇄ SIM ${2 - slot} · ${size} à ${max} SMS (aléatoire)`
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
