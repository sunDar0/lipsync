import { createSdkMcpServer, tool } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import { callApp } from './wire.ts'

const step = z.object({
  action: z.enum(['click', 'point', 'type', 'key', 'scroll', 'drag', 'open_app', 'open_url', 'wait']),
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
  name: z.string().optional().describe('open_app: 앱 이름. click: 누르려는 대상의 이름'),
  url: z.string().optional(),
  ms: z.number().int().min(50).max(5000).optional(),
  risky: z.string().optional().describe('되돌리기 어려운 동작이면 무엇이 일어나는지 한국어로'),
})

async function forward(name: 'act' | 'look', args: unknown) {
  const r = await callApp(name, args)
  const content: ({ type: 'text'; text: string } | { type: 'image'; data: string; mimeType: string })[] =
    [{ type: 'text', text: r.text }]
  if (r.image) content.push({ type: 'image', data: r.image, mimeType: 'image/jpeg' })
  return { content, isError: r.error === true }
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
  ],
})
