import { mkdtemp, rm, writeFile } from "node:fs/promises"
import { createServer, type Server } from "node:http"
import type { AddressInfo } from "node:net"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { afterAll, beforeAll, describe, expect, it } from "vitest"
import { serverHealthy, stopDraining } from "./health.ts"

let status = 200
let server: Server
let port: number
let dir: string

beforeAll(async () => {
  dir = await mkdtemp(join(tmpdir(), "adiutor-health-"))
  server = createServer((request, response) => {
    response.statusCode = request.url === "/healthz" ? status : 404
    response.end()
  })
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve))
  port = (server.address() as AddressInfo).port
})

afterAll(async () => {
  await new Promise((resolve) => server.close(resolve))
  await rm(dir, { recursive: true, force: true })
})

describe("the container health check", () => {
  it("fails while the drain file exists, though the server answers, and passes once the start removes it", async () => {
    const drain = join(dir, "drain")
    expect(await serverHealthy(port, drain)).toBe(true)
    await writeFile(drain, "")
    expect(await serverHealthy(port, drain)).toBe(false)
    await stopDraining(drain)
    expect(await serverHealthy(port, drain)).toBe(true)
  })

  it("fails while /healthz reports a problem", async () => {
    status = 503
    try {
      expect(await serverHealthy(port, join(dir, "drain"))).toBe(false)
    } finally {
      status = 200
    }
  })
})
