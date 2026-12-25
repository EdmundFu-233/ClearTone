#!/usr/bin/env node
const fs = require('fs')
const path = require('path')
const tmpPath = require('os').tmpdir()

// ClearTone: 监控父进程，父进程退出时自动退出
const parentPid = process.ppid
setInterval(() => {
  try {
    process.kill(parentPid, 0) // 检测父进程是否存活
  } catch (e) {
    console.log('Parent process exited, shutting down helper')
    process.exit(0)
  }
}, 2000)

const STARTUP_WAIT_MS = 8000

async function start() {
  // 检测是否存在 anonymous_token 文件,没有则生成
  if (!fs.existsSync(path.resolve(tmpPath, 'anonymous_token'))) {
    fs.writeFileSync(path.resolve(tmpPath, 'anonymous_token'), '', 'utf-8')
  }
  // 启动时刷新匿名 token 与 xeapi 公钥（内部含重试，失败会打日志）
  //
  // 不等它完成就开始监听：弱网下两次注册最多各重试三次，会超过主应用的启动时限，
  // 于是进程被杀、重启、再卡住。业务请求在 server.js 里最多等 STARTUP_WAIT_MS。
  const generateConfig = require('./generateConfig')
  const startupReady = Promise.race([
    generateConfig().catch((err) => {
      console.error('[ClearTone] 启动注册失败:', err && err.message)
    }),
    new Promise((resolve) => setTimeout(resolve, STARTUP_WAIT_MS)),
  ])

  const { constructServer } = require('./server')
  const port = Number(process.env.PORT || '3000')
  const host = process.env.HOST || '127.0.0.1'

  // ClearTone: 鉴权与 X-CT-Cookie 注入都在 `server.js` 的 `constructServer`
  // 里（必须注册在所有路由之前）。原先这里还有一个 `injectAuth(app)`，
  // 但它在 `constructServer()` **之后**才执行 —— 所有路由早已挂载完毕，
  // 命中的请求根本走不到它，属于彻底的死代码。
  // 留着它只会让人以为「改这里就能修 cookie 注入」，实际改了没有任何效果。
  constructServer(undefined, startupReady).then((app) => {
    // Express 5 把监听错误（如 EADDRINUSE）也交给这个回调。必须退出：
    // 上面的父进程监控定时器会让一个没在监听的进程一直活着。
    app.listen(port, host, (err) => {
      if (err) {
        console.error(`ClearTone Helper failed to listen on ${host}:${port}:`, err.message)
        process.exit(1)
      }
      console.log(`ClearTone Helper listening on http://${host}:${port}`)
    })
  }).catch((err) => {
    console.error('Failed to start server:', err)
    process.exit(1)
  })
}
start()
