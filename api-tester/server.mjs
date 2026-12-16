import http from 'node:http'
import { readFileSync } from 'node:fs'
import { WebSocket, WebSocketServer } from 'ws'

const host = '127.0.0.1:17892'
const origin = 'http://' + host
const page = readFileSync(new URL('index.html', import.meta.url))
const capture = readFileSync(new URL('capture.js', import.meta.url))
function target(base, key) {
  const match = /^http:\/\/(?:127\.0\.0\.1|localhost):(\d{1,5})(?:\/v1)?\/?$/.exec(base)
  const port = Number(match?.[1])
  if (!(port >= 1024 && port <= 65535) || port === 17892 || !/^[!-~]{1,512}$/.test(key || ''))
    throw Error('Enter the local TinyASR URL and API key.')
  return { hostname: '127.0.0.1', port, headers: { Authorization: 'Bearer ' + key } }
}

const server = http.createServer((req, res) => {
  res.setHeader('Cache-Control', 'no-store')
  res.setHeader('Content-Security-Policy', "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'; media-src blob:; worker-src 'self'; connect-src 'self' ws://" + host + "; frame-ancestors 'none'; form-action 'none'")
  if (req.headers.host !== host) return res.writeHead(403).end()
  if (req.method === 'GET' && req.url === '/')
    return res.writeHead(200, {'Content-Type':'text/html; charset=utf-8'}).end(page)
  if (req.method === 'GET' && req.url === '/capture.js')
    return res.writeHead(200, {'Content-Type':'text/javascript; charset=utf-8'}).end(capture)
  const upload = req.url === '/v1/audio/transcriptions'
  const chat = req.url === '/v1/chat/completions'
  const chatModels = req.url === '/v1/chat/models'
  if (req.method !== 'POST' || req.headers.origin !== origin ||
      !(upload || chat || chatModels || /^\/v1\/models(?:\/[\w.-]+)?$/.test(req.url)))
    return res.writeHead(403).end()
  function fail(message) {
    if (res.headersSent) return res.destroy()
    res.writeHead(502).end(JSON.stringify({error:{message}}))
  }
  try {
    const options = target(req.headers['x-base'], req.headers['x-key'])
    if (chat) {
      const size = Number(req.headers['content-length'])
      if (!(size > 0 && size <= 1024*1024) || req.headers['content-type'] !== 'application/json')
        return fail('Invalid chat request.')
      options.headers['Content-Length'] = size
      options.headers['Content-Type'] = 'application/json'
    }
    if (upload) {
      const size = Number(req.headers['content-length'])
      if (!(size > 0 && size <= 26*1024*1024)) return fail('Invalid upload size.')
      options.headers['Content-Length'] = size
      options.headers['Content-Type'] = req.headers['content-type']
    }
    const upstream = http.request({...options, path:req.url, method:upload || chat ? 'POST' : 'GET'}, reply => {
      res.writeHead(reply.statusCode, {'Content-Type':reply.headers['content-type'] || 'application/json'})
      reply.on('error', () => res.destroy()).pipe(res)
    })
    upstream.on('error', () => fail('Cannot reach TinyASR. Check the URL and enable Developer API.'))
    upstream.setTimeout(120000, () => upstream.destroy())
    res.on('close', () => upstream.destroy())
    if (upload || chat) req.pipe(upstream)
    else upstream.end()
  } catch (error) { fail(error.message) }
})

const sockets = new WebSocketServer({noServer:true, maxPayload: 65536})
server.on('upgrade', (req, socket, head) => {
  if (req.headers.host !== host || req.headers.origin !== origin || req.url !== '/live')
    return socket.destroy()
  sockets.handleUpgrade(req, socket, head, client => {
    let upstream
    function fail(message) {
      if (client.readyState !== WebSocket.OPEN) return
      client.send(JSON.stringify({type:'error', error:{message}}))
      client.close()
    }
    client.on('error', () => client.terminate())
    client.on('close', () => upstream?.terminate())
    client.once('message', data => {
      try {
        const {base,key} = JSON.parse(data)
        const {port,headers} = target(base,key)
        upstream = new WebSocket('ws://127.0.0.1:' + port + '/v1/realtime?intent=transcription',
          {headers, handshakeTimeout:10000})
        upstream.on('error', () => fail('Realtime connection failed. Check the API key and URL.'))
        upstream.on('close', () => client.close())
        upstream.on('message', data => client.send(data.toString()))
        client.on('message', data => {
          if (upstream.readyState === WebSocket.OPEN) upstream.send(data.toString())
          else fail('Realtime session is unavailable.')
        })
      } catch { fail('Invalid connection settings.') }
    })
  })
})
server.listen(17892, '127.0.0.1', () => console.log(origin))
