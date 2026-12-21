import { createInterface } from 'node:readline'

export type AppTool = 'act' | 'look' | 'peek' | 'menus' | 'reflex' | 'watch' | 'unwatch' | 'speak' | 'watch_me' | 'hide' | 'voice'

export interface Screen { image?: string; text: string }

/** 조작이 끝났을 때 앞에 있던 창. document 는 파일 경로나 웹 주소. */
export interface Place { app: string; window: string; document: string }

/** 앞 말이 끝나고 after 초 만에 이어진 말이다. 한 문장이 쉬는 사이에 끊겼을 수 있다. */
export interface Follow { before: string; after: number }

export type FromApp =
  /** spoken 은 마이크로 들은 말이다. 글로 입력한 말과 달리 비서에게 한 말이 아닐 수 있다. */
  | { t: 'user'; text: string; screen: Screen; fromApp?: boolean; follow?: Follow; halted?: boolean; uid?: number; spoken?: boolean }
  | { t: 'judge'; text: string; what: string }
  | { t: 'result'; id: number; text: string; image?: string; film?: string; error?: boolean; place?: Place }
  | { t: 'forget' }
  | { t: 'watched'; id: number; ok: boolean }
  | { t: 'note'; said: string; place?: Place }
  | { t: 'interrupt' }
  /** 설정 창에서 일정을 취소했다. */
  | { t: 'unschedule'; id: number }
  /** 설정 창에서 허락한 사이트를 지웠다. */
  | { t: 'untrust'; host: string }
  | { t: 'began'; id: number }
  | { t: 'permit'; what: string; allowed: string }

export type ToApp =
  | { t: 'ready' }
  /** 이 계정으로 쓸 수 있는 모델과 지금 쓰는 것. 설정 창이 보여 준다. */
  | { t: 'models'; items: { value: string; name: string; about: string; efforts: string[] }[]; model: string; effort: string }
  | { t: 'busy' }
  | { t: 'idle' }
  | { t: 'halted' }
  | { t: 'judged'; ok: boolean | null; text: string }
  /** 들은 말 하나를 비서가 자기에게 한 말로 받아들였는지. 앱이 주인 목소리를 익히는 데 쓴다. */
  | { t: 'heard'; uid: number; heeded: boolean }
  | { t: 'todos'; items: { what: string; state: string; note: string }[] }
  | { t: 'continue'; text: string; after?: number }
  | { t: 'say'; text: string }
  | { t: 'step'; text: string }
  | { t: 'call'; id: number; name: AppTool; args: unknown }
  | { t: 'error'; message: string; auth: boolean }
  | { t: 'schedule'; next: number | null; count: number }
  | { t: 'due'; id: number; text: string; what: string; level: string; allowed: string; late: number; force: boolean }
  | { t: 'undue'; id: number }
  | { t: 'permitted'; ok: boolean }

export function send(message: ToApp): void {
  process.stdout.write(JSON.stringify(message) + '\n')
}

export function listen(onMessage: (m: FromApp) => void): void {
  const lines = createInterface({ input: process.stdin })
  lines.on('line', (line) => {
    if (!line.trim()) return
    try {
      onMessage(JSON.parse(line) as FromApp)
    } catch (e) {
      console.error('앱 메시지를 처리하지 못함:', e)
    }
  })
  // 앱이 죽으면 두뇌도 함께 끝난다.
  lines.on('close', () => process.exit(0))
}

type Result = Extract<FromApp, { t: 'result' }>
const waiting = new Map<number, (r: Result) => void>()
let nextId = 1

export function callApp(name: AppTool, args: unknown): Promise<Result> {
  const id = nextId++
  return new Promise((resolve) => {
    waiting.set(id, resolve)
    send({ t: 'call', id, name, args })
  })
}

export function settle(result: Result): void {
  waiting.get(result.id)?.(result)
  waiting.delete(result.id)
}
