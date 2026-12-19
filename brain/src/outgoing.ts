import { appendFileSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

/**
 * 이 맥 밖으로 나간 것의 기록. 막는 대신 남겨서, 사용자가 나중에 무엇이 어디로 갔는지 볼 수 있게 한다.
 * 보낸 글의 내용은 남기지 않고 대상과 길이만 적는다.
 */
const folder = join(process.env.LIPSYNC_HISTORY || join(homedir(), 'Library/Application Support/Lipsync/history'), 'outgoing')
const trustedFile = join(folder, 'trusted.json')
const KEEP_DAYS = 30
const day = (d = new Date()) => d.toLocaleDateString('sv-SE')

let task = ''
/** 지금 하는 일을 시킨 말. 기록마다 누가 시킨 일이었는지 함께 적는다. */
export const during = (said: string) => void (task = said.split('\n')[0]!.slice(0, 80))

export function log(kind: string, to: string, size = 0) {
  try {
    mkdirSync(folder, { recursive: true, mode: 0o700 })
    appendFileSync(join(folder, `${day()}.jsonl`), JSON.stringify({ at: new Date().toLocaleTimeString('sv-SE'), kind, to: to.slice(0, 200), size, task }) + '\n', { mode: 0o600 })
  } catch (e) {
    console.error('나간 것을 적지 못함:', e)
  }
}

export function text(days = 1): string {
  const from = day(new Date(Date.now() - (days - 1) * 86_400_000))
  let names: string[] = []
  try {
    names = readdirSync(folder).filter((n) => /^\d{4}-\d\d-\d\d\.jsonl$/.test(n)).sort()
  } catch {
    return ''
  }
  for (const old of names.filter((n) => n.slice(0, 10) < day(new Date(Date.now() - KEEP_DAYS * 86_400_000)))) rmSync(join(folder, old), { force: true })
  return names.filter((n) => n.slice(0, 10) >= from).flatMap((n) =>
    readFileSync(join(folder, n), 'utf8').split('\n').filter(Boolean).map((l) => {
      const e = JSON.parse(l) as { at: string; kind: string; to: string; size: number; task: string }
      return `${n.slice(5, 10)} ${e.at} ${e.kind}: ${e.to}${e.size ? ` (${e.size}자)` : ''}${e.task ? ` / 시킨 말: ${e.task}` : ''}`
    })).slice(-200).join('\n')
}

function trusted(): string[] {
  try {
    return JSON.parse(readFileSync(trustedFile, 'utf8')) as string[]
  } catch {
    return []
  }
}

/** 사용자가 한 번 허락한 사이트. 다음부터는 묻지 않는다. */
export function trust(host: string) {
  const all = trusted()
  if (all.includes(host)) return
  try {
    mkdirSync(folder, { recursive: true, mode: 0o700 })
    writeFileSync(trustedFile, JSON.stringify([...all, host].slice(-300)), { mode: 0o600 })
  } catch (e) {
    console.error('허락한 사이트를 적지 못함:', e)
  }
}

/** 사용자가 설정에서 허락을 거뒀다. 다음에는 다시 묻는다. */
export function untrust(host: string) {
  try {
    writeFileSync(trustedFile, JSON.stringify(trusted().filter((h) => h !== host)), { mode: 0o600 })
  } catch (e) {
    console.error('허락한 사이트를 지우지 못함:', e)
  }
}

/**
 * 주소를 여는 것만으로도 값이 그 사이트로 간다. 긴 값을 실은 주소이고, 그 사이트가 사용자의 말에도 허락한 목록에도 없으면
 * 사용자에게 물을 까닭을 돌려준다. 뜻을 헤아리지 않는 최소한의 그물이다.
 */
export function carries(raw: string, said: string): { host: string; why: string } | null {
  let url: URL
  try {
    url = new URL(raw.includes('://') ? raw : `https://${raw}`)
  } catch {
    return null
  }
  let load = url.search + url.hash
  try {
    load = decodeURIComponent(load)
  } catch { /* 풀리지 않으면 그대로 센다 */ }
  const longest = Math.max(0, ...url.pathname.split('/').map((p) => p.length))
  if (load.length <= 80 && longest <= 120) return null
  if (said.toLowerCase().includes(url.hostname.toLowerCase()) || trusted().includes(url.hostname)) return null
  return { host: url.hostname, why: `${url.hostname} 에 ${Math.max(load.length, longest)}자짜리 값을 실은 주소를 엽니다. 사용자가 말한 적 없는 사이트입니다` }
}
