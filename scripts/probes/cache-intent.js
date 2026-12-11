#!/usr/bin/env node
'use strict'

/*
 * 离线验证 helper 的缓存边界：
 *   - 普通 GET 连续两次使用同一批（两分钟缓存）；
 *   - X-ApiCache-Bypass 显式刷新拿到下一批；
 *   - 成功写操作清掉旧 GET，下一次普通 GET 也不会看到写前快照。
 *
 * 使用仓库内 vendored apicache 与 constructServer，不访问网易云。
 */
const assert = require('assert')
const path = require('path')

process.env.CT_AUTH_TOKEN = 'cache-intent-fixture'

async function main() {
  const apiRoot = path.join(
    __dirname,
    '../../ClearTone/Resources/HelperRuntime/api',
  )
  const { constructServer } = require(path.join(apiRoot, 'server.js'))
  let sequence = 0
  const moduleDefs = [
    {
      route: '/fixture',
      module: async () => {
        sequence += 1
        return { status: 200, body: { code: 200, value: sequence } }
      },
    },
    {
      route: '/write',
      module: async () => {
        sequence += 1
        return { status: 200, body: { code: 200, value: sequence } }
      },
    },
  ]
  const app = await constructServer(moduleDefs)
  const server = app.listen(0, '127.0.0.1')
  await new Promise((resolve, reject) => {
    server.once('listening', resolve)
    server.once('error', reject)
  })
  const base = `http://127.0.0.1:${server.address().port}`
  const headers = { 'X-CT-Token': process.env.CT_AUTH_TOKEN }
  const json = async (url, init = {}) => {
    const response = await fetch(base + url, {
      ...init,
      headers: { ...headers, ...(init.headers || {}) },
    })
    assert.strictEqual(response.status, 200)
    return response.json()
  }

  try {
    assert.deepStrictEqual(await json('/fixture'), { code: 200, value: 1 })
    assert.deepStrictEqual(
      await json('/fixture'),
      { code: 200, value: 1 },
      '普通读取应命中两分钟缓存',
    )
    assert.deepStrictEqual(
      await json('/fixture', { headers: { 'X-ApiCache-Bypass': 'true' } }),
      { code: 200, value: 2 },
      '显式刷新必须越过 Node 缓存',
    )
    assert.deepStrictEqual(await json('/write', { method: 'POST' }), {
      code: 200,
      value: 3,
    })
    assert.deepStrictEqual(
      await json('/fixture'),
      { code: 200, value: 4 },
      '成功写后旧 GET 缓存必须失效',
    )
    console.log('cache-intent probe passed: normal=1,1 bypass=2 write=3 after-write=4')
  } finally {
    await new Promise((resolve) => server.close(resolve))
    // apicache 的条目计时器会再活最多两分钟，探针完成后主动结束。
    setTimeout(() => process.exit(0), 0).unref()
  }
}

main().catch((error) => {
  console.error(error)
  process.exit(1)
})
