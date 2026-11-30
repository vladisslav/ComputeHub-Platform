import assert from 'node:assert/strict'
import test from 'node:test'
import { acceptedOperation, OperationWatch } from '../src/ui/operation-watch.ts'
import type { ApiReply, Operation } from '../src/contract.ts'

const first = '11111111-1111-4111-8111-111111111111'
const second = '22222222-2222-4222-8222-222222222222'
const observed = (id: string, status: Operation['status']): Operation => ({
  id, status, instance_id: second, action: 'provision', attempts: 1, error_code: null,
  created_at: '', updated_at: '', completed_at: null,
})

test('only a valid 202 acknowledgement starts operation supervision', () => {
  const reply: ApiReply = { source: 'live', status: 202, body: { operation_id: first, instance_id: second },
    headers: { location: '/v1/operations/' + first }, elapsedMs: 0 }
  assert.equal(acceptedOperation(reply)?.operation_id, first)
  assert.equal(acceptedOperation({ ...reply, headers: { location: '/v1/operations/' + second } }), undefined)
  assert.equal(acceptedOperation({ ...reply, body: { operation_id: first, instance_id: 'other' } }), undefined)
  assert.equal(acceptedOperation({ ...reply, transport: 'uncertain' }), undefined)
})

test('independent operations share one polling budget and settle separately', () => {
  const watch = new OperationWatch()
  watch.track(first, 0)
  assert.equal(watch.take(0), first)
  watch.track(second, 20)
  assert.equal(watch.take(999), undefined)
  assert.equal(watch.take(1000), second)
  watch.observe(observed(first, 'succeeded'))
  assert.equal(watch.take(2000), second)
  watch.observe(observed(second, 'running'))
  assert.equal(watch.hasActive(2000), true)
  watch.observe(observed(second, 'failed'))
  assert.equal(watch.hasActive(2000), false)
})

test('expiry pauses observation, retains identity, and explicit recheck renews only that operation', () => {
  const watch = new OperationWatch()
  watch.track(first, 0)
  watch.track(second, 1000)
  assert.deepEqual(watch.expired(90000), [first])
  assert.equal(watch.take(90000), second)
  watch.track(first, 90000)
  assert.deepEqual(watch.expired(90000), [first])
  watch.track(first, 90001, true)
  assert.equal(watch.take(91000), first)
  assert.deepEqual(watch.expired(91000), [second])
  watch.clear()
  assert.equal(watch.hasActive(91000), false)
})

test('resetting one simulation does not touch another simulation or its records', async () => {
  const { SimulationAdapter } = await import('../src/simulation.ts')
  const management = new SimulationAdapter()
  const guided = new SimulationAdapter()
  const node = { method: 'POST' as const, path: '/v1/nodes', body: { name: 'independent', total: { vcpu: 16, memory_mib: 32768, disk_mib: 524288 } } }
  assert.equal((await management.exchange(node)).status, 201)
  guided.setFault('postgres')
  guided.tick()
  guided.reset()
  const query = { method: 'GET' as const, path: '/v1/nodes', query: { limit: '100' } }
  assert.match(JSON.stringify((await management.exchange(query)).body), /independent/)
  assert.doesNotMatch(JSON.stringify((await guided.exchange(query)).body), /independent/)
  await guided.exchange({ ...node, body: { ...node.body, name: 'scenario-only' } })
  management.reset()
  assert.match(JSON.stringify((await guided.exchange(query)).body), /scenario-only/)
  assert.doesNotMatch(JSON.stringify((await management.exchange(query)).body), /independent/)
})
