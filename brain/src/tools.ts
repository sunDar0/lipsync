import { createSdkMcpServer, tool } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import * as guides from './guides.ts'
import * as notes from './notes.ts'
import * as history from './history.ts'
import * as work from './work.ts'
import * as todos from './todos.ts'
import { callApp, send, type AppTool } from './wire.ts'

const step = z.object({
  action: z.enum(['click', 'point', 'menu', 'type', 'key', 'scroll', 'drag', 'open_app', 'open_url', 'open_file', 'wait']),
  target: z.number().int().optional().describe('click, point, scroll: 최근 요소 목록의 번호'),
  x: z.number().optional().describe('click, point, scroll, drag 시작점: 이미지 픽셀 좌표'),
  y: z.number().optional(),
  to_x: z.number().optional().describe('drag 끝점'),
  to_y: z.number().optional(),
  button: z.enum(['left', 'right']).optional(),
  count: z.number().int().min(1).max(3).optional().describe('click 횟수. 두 번 누르기는 2'),
  text: z.string().optional().describe('type: 입력할 글. 줄바꿈과 탭은 실제 키로 눌린다. point: 그 자리 옆에 띄울 짧은 안내'),
  keys: z.string().optional().describe('key: cmd+shift+t, return, esc, down 같은 조합'),
  direction: z.enum(['up', 'down', 'left', 'right']).optional(),
  amount: z.number().min(0.1).max(10).optional().describe('scroll: 화면 높이의 배수. 기본 0.7'),
  app: z.string().optional().describe('click: 앞쪽 앱이 아닌 다른 앱의 창을 좌표로 누를 때 그 앱 이름'),
  path: z.string().optional().describe('menu: 앞쪽 앱의 메뉴를 열지 않고 바로 실행한다. 예: 파일 > 내보내기. open_file: 열 문서나 폴더의 전체 경로'),
  name: z.string().optional().describe('open_app: 앱 이름. click: 누르려는 대상의 이름'),
  url: z.string().optional(),
  ms: z.number().int().min(50).max(5000).optional(),
  risky: z.string().optional().describe('되돌리기 어려운 동작이면 무엇이 일어나는지 한국어로'),
})

/** 이번 일에서 실제로 성공한 조작이 있었는지. 해 보지 않은 방법은 저장하지 못하게 한다. */
let acted = false
/** 이번 일에서 거쳐 간 자리와 실행한 메뉴. 입력한 글의 내용은 담지 않는다. */
let did: string[] = []
/** 되돌아볼 만한 일이었는지 가늠하는 수. 노트를 적으면 처음부터 다시 센다. */
let effort = { acts: 0, fails: 0 }
export const worthReflecting = () => effort.fails >= 1 || effort.acts >= 4
export const reflected = () => void (effort = { acts: 0, fails: 0 })
export function startTurn(): string[] {
  const done = did
  work.reset()
  acted = false
  did = []
  return done
}

function note(line: string) {
  if (line && did.at(-1) !== line && did.length < 12) did.push(line)
}

/** 사용자가 마지막으로 한 말. 계속하는 일을 정말 그만두라고 했는지 확인하는 데 쓴다. */
let lastSaid = ''
export function heard(text: string) {
  lastSaid = text
}

/** 저장만 하거나 저장이 들어 있는 조작인지. */
const saves = (args: unknown) =>
  (args as { steps: { action: string; keys?: string; path?: string }[] }).steps.some((s) => /^(cmd|command)\+s$/i.test(s.keys ?? '') || (s.action === 'menu' && /> *(저장|save)$/i.test(s.path ?? '')))

let onForget: (gone: ((e: history.Entry) => boolean) | null) => void = () => {}
export function whenForgotten(f: typeof onForget) {
  onForget = f
}

async function forward(name: AppTool, args: unknown) {
  const r = await callApp(name, args)
  if (name === 'act') {
    effort.acts++
    work.didAct(saves(args))
    if (r.error || /^\d+\. 실패/m.test(r.text)) effort.fails++
    // 되돌리기를 썼으면 뜻대로 되지 않은 것이다.
    else if ((args as { steps: { keys?: string }[] }).steps.some((s) => /^cmd\+z$/i.test(s.keys ?? ''))) effort.fails++
    if (!r.error) {
      acted = true
      for (const s of (args as { steps: { action: string; path?: string }[] }).steps)
        if (s.action === 'menu' && s.path) note(`메뉴 ${s.path}`)
    }
    if (r.place) note(history.placeLine(r.place))
  }
  const content: ({ type: 'text'; text: string } | { type: 'image'; data: string; mimeType: string })[] =
    [{ type: 'text', text: [r.text, r.place && notes.forPlace(r.place)].filter(Boolean).join('\n\n') }]
  if (r.image) content.push({ type: 'image', data: r.image, mimeType: 'image/jpeg' })
  return { content, isError: r.error === true }
}

function local(work: () => string) {
  try {
    return { content: [{ type: 'text' as const, text: work() }] }
  } catch (e) {
    return { content: [{ type: 'text' as const, text: e instanceof Error ? e.message : String(e) }], isError: true }
  }
}

/** 도구 묶음 하나는 대화 하나에만 연결된다. 대화를 새로 열 때마다 새로 만든다. */
export const makeMacServer = () => createSdkMcpServer({
  name: 'mac',
  version: '0.1.0',
  alwaysLoad: true,
  tools: [
    tool(
      'act',
      '맥을 조작한다. steps 를 순서대로 실행하고 단계별 결과와 새 화면을 돌려준다. 한 단계가 실패하면 거기서 멈춘다.',
      { steps: z.array(step).min(1).max(20) },
      async (args) => {
        // 계속하는 일은 차례마다 진행을 적으므로 따로 막지 않는다.
        const missing = todos.keeping() ? '' : work.missingStep(saves(args))
        return missing ? { content: [{ type: 'text' as const, text: missing }], isError: true } : forward('act', args)
      },
    ),
    tool(
      'look',
      '지금 화면을 다시 본다. region 을 주면 그 부분만 확대해서 본다.',
      {
        display: z.number().int().optional().describe('볼 모니터 번호. 없으면 지금 보던 모니터'),
        region: z
          .object({ x: z.number(), y: z.number(), width: z.number(), height: z.number() })
          .optional()
          .describe('전체 화면 이미지의 픽셀 기준 영역'),
      },
      (args) => forward('look', args),
    ),
    tool(
      'menus',
      '앞쪽 앱의 메뉴 전체를 열지 않고 읽는다. 단축키도 함께 나온다. 앱의 기능을 모를 때 가장 먼저 쓴다.',
      { query: z.string().optional().describe('이 낱말들 중 하나라도 들어간 항목만. 한국어와 영어를 같이 적어도 된다') },
      (args) => forward('menus', args),
    ),
    tool(
      'watch',
      '오래 걸리는 일을 답을 마친 뒤에도 앱이 뒤에서 지켜보게 한다. 끝나면 앱이 사용자에게 알리거나 then 을 이어서 시킨다.',
      {
        kind: z.enum(['app', 'file', 'text', 'look']).describe('app: 앱 설치가 끝남. 앱 설치에는 항상 이것을 쓴다. file: 파일 내려받기나 내보내기가 끝남. text: 앱 창에 글이 나타나거나 사라짐. look: 셋으로 알 수 없을 때만, after_sec 뒤에 당신이 화면을 다시 확인'),
        what: z.string().min(2).max(60).describe('사용자에게 보일 짧은 이름. 예: 크롬 설치'),
        name: z.string().optional().describe('app: 설치되는 앱 이름. text: 볼 앱 이름'),
        path: z.string().optional().describe('file: 생길 파일의 전체 경로. 모르면 비워 두며, 그러면 다운로드 폴더를 본다'),
        text: z.string().optional().describe('text: 찾을 글. 끝났을 때만 보이거나 끝나면 사라지는 글'),
        gone: z.boolean().optional().describe('text: 글이 사라지면 끝난 것이면 true'),
        after_sec: z.number().min(30).max(3600).optional().describe('look: 몇 초 뒤에 확인할지'),
        then: z.string().max(300).optional().describe('사용자가 끝난 뒤에 하라고 시킨 일만. 시키지 않았으면 비운다'),
        limit_min: z.number().min(1).max(240).optional().describe('최대 몇 분 지켜볼지. 기본 60'),
        todo: z.number().int().optional().describe('이 일이 [할 일 목록]에 있으면 그 번호'),
      },
      async ({ todo, ...args }) => {
        const r = await forward('watch', args)
        const text = r.content[0]?.type === 'text' ? r.content[0].text : ''
        const watch = Number(text.match(/\(id (\d+)\)/)?.[1])
        if (!r.isError && watch) {
          const known = todo !== undefined && todos.pending().some((t) => t.id === todo)
          if (known) todos.set(todo, { state: 'watch', watch })
          else todos.add(args.what, 'watch', { watch })
        }
        return r
      },
    ),
    tool(
      'unwatch',
      '지켜보기를 그만둔다. id 가 없으면 전부.',
      { id: z.number().int().optional() },
      async (args) => {
        const r = await forward('unwatch', args)
        if (!r.isError) todos.watched(args.id ?? null, 'cancelled')
        return r
      },
    ),
    tool(
      'keep',
      '사용자가 멈추라고 할 때까지 되풀이할 일을 시작하거나, 한 차례를 마치며 진행 상황을 적는다. 답을 마치면 앱이 wait_sec 뒤에 다음 차례를 시킨다. "계속해", "멈출 때까지"라고 시킨 일에만 쓴다.',
      {
        id: z.number().int().optional().describe('[할 일 목록]에 있는 번호. 처음 시작할 때는 비운다'),
        what: z.string().min(2).max(120).optional().describe('처음 시작할 때: 무엇을 계속하는지'),
        progress: z.string().max(300).optional().describe('지금 단계와 수치, 이번 차례에 한 일, 다음 차례에 할 일. 진전이 있는지 다음에 견줄 수 있게 숫자로 적는다'),
        order: z.string().max(200).optional().describe('계속하는 동안 사용자가 새로 덧붙인 지시. 다음 차례에도 지킬 수 있게 무엇을 어떻게 바꾸는지 풀어서 적는다'),
        better: z.string().max(200).optional().describe('차례를 마칠 때 꼭 적는다. 이번에 본 화면들에서 목적에 도움이 되는데 아직 안 한 것. 없으면 없음'),
        wait_sec: z.number().min(1).max(600).optional().describe('다음 차례까지 쉴 시간. 바로 할 일이 남았으면 1, 저절로 진행되는 동안이면 길게'),
      },
      async ({ id, what, progress, order, better, wait_sec }) =>
        local(() => {
          if (progress !== undefined && !better) throw new Error('better 가 빠졌다. 이번에 본 화면을 떠올려, 목적에 도움이 되는데 아직 안 한 것을 적는다.')
          const missed = better && !/^없음/.test(better) ? ` / 다음에 먼저 할 것: ${better}` : ''
          if (progress !== undefined) progress += missed
          const patch = { state: 'keep' as const, ...(progress !== undefined && { note: progress }), wait: wait_sec ?? 3 }
          const now = todos.keeping()
          if (order) Object.assign(patch, { orders: [...(now?.orders ?? []), order].slice(-8) })
          if (id !== undefined) todos.set(id, patch)
          else if (now) todos.set(now.id, { ...patch, ...(what && { what }) })
          else if (what) todos.add(what, 'keep', { note: progress ?? '', wait: wait_sec ?? 3, ...(order && { orders: [order] }) })
          else throw new Error('처음 시작할 때는 what 이 있어야 한다.')
          return '적었다. 이번 차례를 마쳤으면 답을 마친다. 다음 차례는 앱이 시킨다.'
        }),
    ),
    tool(
      'todo',
      '[할 일 목록]을 고친다. 둘 이상의 일이 겹쳤을 때 순서를 정하고, 끝낸 일을 표시한다.',
      {
        items: z.array(z.object({
          id: z.number().int().optional().describe('고칠 일의 번호. 새로 적을 때는 비운다'),
          what: z.string().min(2).max(200).optional().describe('무엇을 하는 일인지. 새로 적을 때는 꼭 쓴다'),
          state: z.enum(['now', 'later', 'paused', 'done', 'failed', 'cancelled']),
          note: z.string().max(200).optional().describe('어디까지 했고 무엇이 남았는지'),
        })).min(1).max(10),
      },
      async ({ items }) =>
        local(() => {
          for (const { id, what, state, note } of items) {
            if (id !== undefined && id === todos.keeping()?.id && state !== 'failed' && !todos.endsKeeping(lastSaid))
              throw new Error('계속하는 일은 사용자가 그만두라고 분명히 말해야 끝난다. 이번 말은 하는 방법이나 순서를 바꾸라는 뜻이다. keep 의 order 에 적고, 같은 프로그램 안에서 그 말대로 바꿔 계속한다.')
            if (id !== undefined) todos.set(id, { state, ...(what && { what }), ...(note !== undefined && { note }) })
            else if (what) todos.add(what, state, { note: note ?? '' })
            else throw new Error('새로 적을 일에는 what 이 있어야 한다.')
          }
          return todos.text()
        }),
    ),
    tool(
      'plan',
      '한두 번의 조작으로 끝나지 않거나 결과의 질이 중요한 일을 시작하기 전에 쓴다. 완성 기준을 세우고 방법을 견주어 고른다.',
      {
        goal: z.string().min(2).max(200).describe('사용자가 정말 이루려는 것. 말에 빠진 것은 상식에 맞게 채운다'),
        criteria: z.array(z.string().min(2).max(160)).min(1).max(6).describe('잘하는 사람이 보아도 완벽하다고 할 기준. 화면에서 확인할 수 있게 적는다. 그대로 두어야 할 것도 넣는다'),
        ways: z.array(z.object({
          how: z.string().max(160).describe('도구나 기능과 순서'),
          judge: z.string().max(160).describe('속도와 결과의 질'),
        })).min(1).max(4).describe('할 수 있는 방법들. 가장 좋은 것을 맨 앞에'),
        research: z.boolean().describe('먼저 검색해야 하는지. 방법을 짐작조차 못 하거나, 틀리면 되돌릴 수 없거나 처음부터 다시 해야 할 때만 true. 되돌릴 수 있는 일은 해 보면서 배우는 편이 빠르다'),
      },
      async ({ goal, criteria, ways, research }) =>
        local(() => {
          send({ t: 'step', text: research ? '더 좋은 방법을 찾는 중' : `방법을 정했어요: ${ways[0]!.how.slice(0, 60)}` })
          return work.plan(goal, criteria, research)
        }),
    ),
    tool(
      'review',
      '결과를 완성 기준과 견준다. 하나라도 맞지 않으면 끝내지 않고 계속 고친다.',
      {
        checks: z.array(z.object({
          met: z.boolean().describe('화면에서 분명히 확인한 것만 true. 짐작이면 false'),
          seen: z.string().max(200).describe('화면에서 실제로 본 것'),
        })).min(1).max(6).describe('plan 의 기준 순서대로'),
        flaws: z.array(z.string().min(2).max(160)).max(8).describe('확대해서 본 결과에 남아 있는 흠을 작은 것까지 모두. 틈, 어긋남, 번짐, 건드리면 안 되는 곳의 변화. 정말 없을 때만 빈 목록'),
        next: z.string().max(300).default('').describe('맞지 않는 것이 있으면 원인과 다음에 해 볼 방법'),
      },
      async ({ checks, flaws, next }) =>
        local(() => {
          const text = work.review(checks, flaws, next)
          const left = checks.filter((c) => !c.met).length + flaws.length
          send({ t: 'step', text: left ? `고칠 곳 ${left}개, 다시 하는 중` : '결과를 확인했어요' })
          return text
        }),
    ),
    tool(
      'learn',
      '프로그램의 노트에 배운 것을 적거나 고친다. 다음에 그 프로그램이 앞에 나오면 앱이 노트를 자동으로 보여 준다.',
      {
        app: z.string().min(1).max(60).describe('화면에 나온 앞쪽 앱 이름 그대로. 웹 서비스면 그 서비스 이름'),
        add: z.array(z.object({
          kind: z.enum(notes.KINDS),
          text: z.string().min(2).max(240).describe('다음에도 쓸 수 있는 한 가지 사실. 짐작이면 짐작이라고 적는다. 좌표, 개인 정보, 이번에만 맞는 값은 적지 않는다'),
        })).max(12).default([]),
        remove: z.array(z.number().int()).max(40).default([]).describe('틀렸거나 합친 줄의 번호'),
      },
      async ({ app, add, remove }) =>
        local(() => {
          const text = notes.learn(app, add, remove)
          reflected()
          send({ t: 'step', text: `배운 것을 적었어요: ${app}` })
          return text
        }),
    ),
    tool(
      'read_guide',
      '전에 익힌 사용법을 읽는다.',
      { id: z.string() },
      async ({ id }) =>
        local(() => {
          const text = guides.show(id)
          send({ t: 'step', text: '익혀 둔 사용법을 보는 중' })
          return text
        }),
    ),
    tool(
      'save_guide',
      '방금 찾아내서 성공한 사용법을 다음에 쓰도록 저장한다.',
      {
        app: z.string().min(1).max(40).describe('앱이나 웹 서비스 이름'),
        title: z.string().min(2).max(80).describe('무엇을 하는 방법인지'),
        steps: z.array(z.string().min(2).max(240)).min(1).max(30).describe('메뉴 경로, 단축키, 버튼 이름으로 적은 순서. 좌표와 요소 번호는 적지 않는다'),
        caution: z.string().max(600).optional().describe('실패했던 방법과 주의할 점'),
        source: z.string().max(200).optional().describe('참고한 웹 주소. 앱에서 직접 알아냈으면 비운다'),
        replaces: z.string().optional().describe('고쳐 쓸 기존 사용법의 id'),
      },
      async ({ replaces, ...draft }) =>
        local(() => {
          if (!acted) throw new Error('이번에 실제로 성공한 조작이 없어 저장하지 않았다.')
          const g = guides.save({ ...draft, caution: draft.caution ?? '', source: draft.source ?? '' }, replaces)
          send({ t: 'step', text: `사용법을 익혔어요: ${g.title}` })
          return `저장했다. id ${g.id}`
        }),
    ),
    tool(
      'report_guide',
      '읽은 사용법대로 해 본 결과를 기록한다.',
      { id: z.string(), worked: z.boolean() },
      async ({ id, worked }) => local(() => guides.report(id, worked)),
    ),
    tool(
      'forget_guide',
      '사용자가 잊으라고 한 사용법을 지운다.',
      { id: z.string() },
      async ({ id }) => local(() => guides.remove(id)),
    ),
    tool(
      'recall',
      '지난 30일 동안 시킨 말과 한 일, 열었던 앱과 파일과 주소의 기록을 찾는다.',
      {
        query: z.string().optional().describe('이 낱말들 중 하나라도 들어간 기록만'),
        date: z.string().regex(/^\d{4}-\d\d-\d\d$/).optional().describe('그날 기록만. 예: 2026-01-31'),
      },
      async ({ query, date }) =>
        local(() => {
          send({ t: 'step', text: '지난 기록을 찾는 중' })
          return history.search(query, date)
        }),
    ),
    tool(
      'forget_history',
      '사용자가 지우라고 한 작업 기록을 지운다. 되돌릴 수 없다.',
      {
        all: z.boolean().optional().describe('전부 지우라고 분명히 말했을 때만 true'),
        date: z.string().regex(/^\d{4}-\d\d-\d\d$/).optional().describe('그날 기록만'),
        query: z.string().min(2).optional().describe('이 글이 그대로 들어간 기록만. date 와 함께 주면 둘 다 맞는 것만'),
      },
      async ({ all, date, query }) =>
        local(() => {
          if (all) {
            history.clear()
            onForget(null)
            return '기록을 모두 지웠다.'
          }
          if (!date && !query) throw new Error('무엇을 지울지 정하지 않았다.')
          const match = (e: history.Entry) =>
            (!date || history.isOn(date)(e)) && (!query || `${e.said} ${e.did.join(' ')}`.toLowerCase().includes(query.toLowerCase()))
          const n = history.forget(match)
          onForget(match)
          return `${n}건을 지웠다.`
        }),
    ),
  ],
})
