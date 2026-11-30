import type { Capacity } from '../contract.ts'

export const API_QUANTITY_MAX = 2147483647
export const MIB_PER_GIB = 1024
export const GIB_FIELD_MAX = Math.floor(API_QUANTITY_MAX / MIB_PER_GIB)

export function resourceQuantities(cpu: string, memory: string, disk: string): Capacity | undefined {
  const integers = [cpu, memory, disk].map(input => /^[0-9]+$/.test(input) ? Number(input) : NaN)
  const [vcpu, memoryGib, diskGib] = integers
  const result = { vcpu, memory_mib: memoryGib * MIB_PER_GIB, disk_mib: diskGib * MIB_PER_GIB }
  if (Object.values(result).every(value => Number.isSafeInteger(value) && value > 0 && value <= API_QUANTITY_MAX)) return result
}

export function capacityAfter(available: Capacity, asked: Capacity): Capacity {
  return {
    vcpu: available.vcpu - asked.vcpu,
    memory_mib: available.memory_mib - asked.memory_mib,
    disk_mib: available.disk_mib - asked.disk_mib,
  }
}

// Every integer MiB value has a terminating decimal in GiB with at most ten fractional digits.
export function quantity(value: number, dimension: keyof Capacity, locale: string) {
  return new Intl.NumberFormat(locale, { maximumFractionDigits: 10 }).format(
    dimension === 'vcpu' ? value : value / MIB_PER_GIB,
  )
}

export function resourceUnit(dimension: keyof Capacity, locale: string) {
  return dimension === 'vcpu' ? 'vCPU' : locale === 'ru' ? 'ГиБ' : 'GiB'
}

export function displayGiB(resources: Capacity, locale: string) {
  return [quantity(resources.vcpu, 'vcpu', locale) + ' vCPU',
    quantity(resources.memory_mib, 'memory_mib', locale) + ' ' + resourceUnit('memory_mib', locale) + (locale === 'ru' ? ' ОЗУ' : ' RAM'),
    quantity(resources.disk_mib, 'disk_mib', locale) + ' ' + resourceUnit('disk_mib', locale) + (locale === 'ru' ? ' диска' : ' disk'),
  ].join(' · ')
}
