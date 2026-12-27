// Antigravity identifies an answer by trajectory and step, and each option by its id.
// Aeon identifies the call by planner step and position, and the choices by their labels.

import type { HostDecision, Reply } from './protocol.ts'

interface Entry {
  question: string
  options?: { id: string; text: string }[]
  isMultiSelect?: boolean
}

export interface Step {
  status?: string
  type?: string
  plannerResponse?: { toolCalls?: { id: string; name: string }[] }
  metadata?: {
    toolCall?: { id: string }
    sourceTrajectoryStepInfo?: { cascadeId: string; trajectoryId: string; stepIndex: number }
  }
  requestedInteraction?: { askQuestion?: { questions?: Entry[] } }
}

export interface Card {
  trajectoryId: string
  stepIndex: number
  questions: Entry[]
  call: string
}

export interface Interaction {
  trajectoryId: string
  stepIndex: number
  askQuestion: {
    responses: (Entry & { selectedOptionIds?: string[]; writeInResponse?: string; skipped?: boolean })[]
  }
}

/** Only a waiting interaction has live option ids. Other tools can finish out of order. */
export function waitingCards(session: string, planner: number, steps: Step[]): Card[] {
  const calls = steps[0]?.plannerResponse?.toolCalls
  if (!calls) return []
  const cards: Card[] = []
  for (const step of steps) {
    if (step.type !== 'CORTEX_STEP_TYPE_ASK_QUESTION' || step.status !== 'CORTEX_STEP_STATUS_WAITING') continue
    const source = step.metadata?.sourceTrajectoryStepInfo
    const id = step.metadata?.toolCall?.id
    const questions = step.requestedInteraction?.askQuestion?.questions
    if (!id || !source?.trajectoryId || source.cascadeId !== session || !Number.isInteger(source.stepIndex)) continue
    const index = calls.findIndex(c => c.id === id && c.name === 'ask_question')
    if (index < 0 || !questions?.length) continue
    // Duplicate labels or questions would make the phone's reply ambiguous.
    if (!distinct(questions.map(q => q.question)) || questions.some(q =>
      !distinct((q.options ?? []).map(o => o.text)) || !distinct((q.options ?? []).map(o => o.id))
    )) continue
    cards.push({ trajectoryId: source.trajectoryId, stepIndex: source.stepIndex, questions, call: `s${planner}-${index}` })
  }
  return cards
}

function distinct(values: string[]): boolean {
  return values.every(v => typeof v === 'string' && v !== '') && new Set(values).size === values.length
}

export function decision(session: string, id: string, card: Card): HostDecision {
  const questions = card.questions.map(q => ({
    question: q.question,
    ...(q.options?.length ? { options: q.options.map(o => ({ label: o.text })) } : {}),
    ...(q.isMultiSelect ? { multi_select: true } : {}),
  }))
  return {
    session, id, call: card.call, tool_name: 'ask_question', input: { questions },
    tool: { name: 'ask_question', kind: 'question', questions },
    ask: { kind: 'questions', offers: [{ type: 'answers' }, { type: 'deny' }] },
    beside: true,
  }
}

/** The phone omits skipped questions and sends a denial when all were skipped. */
export function interaction(card: Card, reply: Reply): Interaction {
  if (reply.type !== 'answers' && reply.type !== 'deny') throw new Error('Unexpected question reply')
  const given = reply.type === 'answers' ? reply.answers : []
  const answers = new Map(given.map(a => [a.question, a]))
  if (answers.size !== given.length) throw new Error('Repeated answer')
  const responses = card.questions.map(q => {
    const answer = answers.get(q.question)
    if (!answer) return { ...q, skipped: true }
    answers.delete(q.question)
    const selectedOptionIds = (answer.picked ?? []).map(label => {
      const option = q.options?.find(o => o.text === label)
      if (!option) throw new Error('Unknown option')
      return option.id
    })
    const text = answer.text?.trim()
    const count = selectedOptionIds.length + (text ? 1 : 0)
    if (!count || (!q.isMultiSelect && count > 1) || !distinct(selectedOptionIds)) throw new Error('Invalid selection')
    return { ...q, selectedOptionIds, ...(text ? { writeInResponse: text } : {}) }
  })
  if (answers.size) throw new Error('Unknown question')
  return { trajectoryId: card.trajectoryId, stepIndex: card.stepIndex, askQuestion: { responses } }
}
