import { createSdkMcpServer, tool } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import * as guides from './guides.ts'
import * as history from './history.ts'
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
export function startTurn(): string[] {
  const done = did
  acted = false
  did = []
  return done
}

function note(line: string) {
  if (line && did.at(-1) !== line && did.length < 12) did.push(line)
}

let onForget: (gone: ((e: history.Entry) => boolean) | null) => void = () => {}
export function whenForgotten(f: typeof onForget) {
  onForget = f
}

async function forward(name: AppTool, args: unknown) {
  const r = await callApp(name, args)
  if (name === 'act') {
    if (!r.error) {
      acted = true
      for (const s of (args as { steps: { action: string; path?: string }[] }).steps)
        if (s.action === 'menu' && s.path) note(`메뉴 ${s.path}`)
    }
    if (r.place) note(history.placeLine(r.place))
  }
  const content: ({ type: 'text'; text: string } | { type: 'image'; data: string; mimeType: string })[] =
    [{ type: 'text', text: r.text }]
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

export const macServer = createSdkMcpServer({
  name: 'mac',
  version: '0.1.0',
  alwaysLoad: true,
  tools: [
    tool(
      'act',
      '맥을 조작한다. steps 를 순서대로 실행하고 단계별 결과와 새 화면을 돌려준다. 한 단계가 실패하면 거기서 멈춘다.',
      { steps: z.array(step).min(1).max(20) },
      (args) => forward('act', args),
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
        steps: z.array(z.string().min(2).max(240)).min(1).max(15).describe('메뉴 경로, 단축키, 버튼 이름으로 적은 순서. 좌표와 요소 번호는 적지 않는다'),
        caution: z.string().max(300).optional().describe('실패했던 방법과 주의할 점'),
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
