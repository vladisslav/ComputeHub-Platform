import assert from 'node:assert/strict'
import test from 'node:test'
import { API_QUANTITY_MAX, capacityAfter, GIB_FIELD_MAX, resourceQuantities } from '../src/ui/resource-quantities.ts'

test('management quantities preserve vCPU and convert whole GiB to API MiB exactly', () => {
  assert.deepEqual(resourceQuantities('16', '32', '512'), { vcpu: 16, memory_mib: 32768, disk_mib: 524288 })
  assert.deepEqual(resourceQuantities('2', '4', '32'), { vcpu: 2, memory_mib: 4096, disk_mib: 32768 })
})

test('management quantities enforce integer bounds after unit conversion', () => {
  assert.ok(resourceQuantities(String(API_QUANTITY_MAX), String(GIB_FIELD_MAX), String(GIB_FIELD_MAX)))
  assert.equal(resourceQuantities(String(API_QUANTITY_MAX + 1), '1', '1'), undefined)
  assert.equal(resourceQuantities('1', String(GIB_FIELD_MAX + 1), '1'), undefined)
  assert.equal(resourceQuantities('1', '1', String(GIB_FIELD_MAX + 1)), undefined)
  for (const invalid of ['', '0', '-1', '1.5', '1e3']) {
    assert.equal(resourceQuantities('1', invalid, '1'), undefined)
  }
})

test('resource preview exposes shortage without mutating observed availability', () => {
  const available = { vcpu: 2, memory_mib: 4096, disk_mib: 32768 }
  const requested = resourceQuantities('3', '4', '32')!
  assert.deepEqual(capacityAfter(available, requested), { vcpu: -1, memory_mib: 0, disk_mib: 0 })
  assert.deepEqual(available, { vcpu: 2, memory_mib: 4096, disk_mib: 32768 })
})

test('formatting keeps a nonzero MiB remainder and localizes the decimal separator', async () => {
  const { quantity, resourceUnit } = await import('../src/ui/resource-quantities.ts')
  assert.equal(quantity(1, 'memory_mib', 'en'), '0.0009765625')
  assert.equal(quantity(1025, 'disk_mib', 'ru'), '1,0009765625')
  assert.equal(quantity(5120, 'disk_mib', 'en'), '5')
  assert.equal(quantity(16, 'vcpu', 'ru'), '16')
  assert.equal(resourceUnit('memory_mib', 'ru'), 'ГиБ')
})
