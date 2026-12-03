// What DeepSeek Harness's sessions wait on, put to the phones beside DSH's own window.
//
// DSH asks through two waterfalls, `approval/request` and `user-questions/request`, whose later
// listener hands the request to the window's card. The plugin listens first and dispatches the
// request again with a signal of its own, so the window shows its card while the daemon holds the
// decision for the phones. The first answer counts: the window's settles the phones' card, and
// the phone's aborts that signal, which takes the window's card down.

import type { ApprovalOutcome, ApprovalRequest, QuestionItem, QuestionsAnswer, QuestionsRequest } from './dsh.ts'
import type { Ask, HostDecision, HostFrame, Reply, Tool } from './protocol.ts'
import { toolOf } from './tools.ts'

type Args = { [key: string]: unknown }

/** What the decisions need of the rest of the plugin. */
export interface DecisionHost {
  /** Whether the daemon is there to hold a decision. */
  connected(): boolean
  /** The session the apps list for this one: a subagent's is its parent's. */
  root(session: string): string
  send(frame: HostFrame): void
  /** A call of the session's turn under way, by its id. */
  call(session: string, id: string): { name: string; args: Args } | undefined
  /** The latest call to `name` in the session's turn that has no result yet. */
  pendingCall(session: string, name: string): string | undefined
  /** Dispatches the waterfall `name` again from its first listener. */
  redispatch<T>(carrier: object, name: string, request: object, last: () => Promise<T>): Promise<T>
  warn(message: string, error: unknown): void
}

interface Waiting {
  frame: HostDecision
  reply: (reply: Reply) => void
}

/** An error DSH's questions take for "dismissed" (`UserQuestionError` with its code). */
function questionError(code: 'ASK_CANCELLED' | 'NO_PROVIDER', message: string): Error {
  return Object.assign(new Error(message), { name: 'UserQuestionError', code })
}

const PERMISSION: Ask = { kind: 'permission', offers: [{ type: 'allow' }, { type: 'deny' }] }
const QUESTIONS: Ask = { kind: 'questions', offers: [{ type: 'answers' }, { type: 'deny' }] }
// A plan's approval leaves the session in the permission preset it had.
const PLAN: Ask = { kind: 'plan', offers: [{ type: 'approve' }, { type: 'revise' }] }

export class Decisions {
  private readonly waiting = new Map<string, Waiting>()
  /** The requests this plugin dispatched again, which its listener passes on. */
  private readonly ours = new WeakSet<object>()
  private next = 0

  private readonly host: DecisionHost

  constructor(host: DecisionHost) {
    this.host = host
  }

  /** The decisions that wait, to say again to a daemon that connected. */
  frames(): HostFrame[] {
    return [...this.waiting.values()].map(w => ({ type: 'decision', ...w.frame }))
  }

  /** A person's reply from a phone. */
  decide(id: string, reply: Reply): void {
    this.waiting.get(id)?.reply(reply)
  }

  /** The `approval/request` listener: `this` is the agent the request is scoped to. */
  async approval(carrier: object, request: ApprovalRequest, next: () => Promise<ApprovalOutcome>): Promise<ApprovalOutcome> {
    if (this.ours.has(request) || !this.host.connected()) return next()
    const session = request.agent.session.id
    const call = request.callId === undefined ? undefined : this.host.call(session, request.callId)
    const args = call?.args ?? {}
    const frame: HostDecision = {
      session: this.host.root(session),
      id: this.id(),
      ...(request.callId === undefined ? {} : { call: request.callId }),
      tool_name: request.toolName,
      input: args,
      tool: toolOf(request.toolName, args),
      ask: PERMISSION,
      ...(request.displayReason?.en || request.reason ? { reason: request.displayReason?.en ?? request.reason } : {}),
      beside: true,
    }
    return this.race<ApprovalOutcome>(carrier, 'approval/request', request, frame, {
      settle: reply => {
        if (reply.type === 'allow') return 'allowed-once'
        if (reply.type === 'deny') return 'rejected'
        return undefined
      },
      unanswered: () => Promise.resolve('unavailable'),
      aborted: 'cancelled',
    })
  }

  /** The `user-questions/request` listener. */
  async questions(carrier: object, request: QuestionsRequest, next: () => Promise<QuestionsAnswer>): Promise<QuestionsAnswer> {
    const session = request.agent?.session.id
    if (this.ours.has(request) || !this.host.connected() || session === undefined) return next()
    const [first] = request.questions
    const intent = request.questions.length === 1 ? first?.intent : undefined
    let frame: HostDecision
    let settle: (reply: Reply) => QuestionsAnswer | Error | undefined
    if (first !== undefined && intent?.kind === 'plan-review') {
      const call = intent.callId === undefined ? undefined : this.host.call(session, intent.callId)
      const args = call?.args ?? { plan: first.detail ?? '' }
      frame = this.frame(session, intent.callId, 'exit_plan_mode', args, PLAN)
      const keep = first.options?.find(o => o.label !== intent.approve)?.label
      settle = reply => {
        if (reply.type === 'approve') return { answers: [{ id: first.id, selected: [intent.approve] }] }
        if (reply.type !== 'revise') return undefined
        // Any answer but the approving one declines the plan, and DSH gives the model the text.
        const custom = reply.message?.trim() ? { custom: reply.message } : {}
        return { answers: [{ id: first.id, selected: keep === undefined ? [] : [keep], ...custom }] }
      }
    } else if (first !== undefined && intent?.kind === 'approval') {
      const tool: Tool = { name: intent.subject?.name ?? first.header ?? NAME_OF_APPROVAL, subject: { text: first.question }, kind: 'other' }
      frame = { ...this.frame(session, request.wait?.callId, tool.name, {}, PERMISSION), tool }
      settle = reply => {
        if (reply.type === 'allow') return { answers: [{ id: first.id, selected: [intent.approve] }] }
        if (reply.type === 'deny') return { answers: [{ id: first.id, selected: [intent.reject] }] }
        return undefined
      }
    } else {
      const asked = { questions: request.questions.map(questionArgs) }
      const call = request.wait?.callId ?? this.host.pendingCall(session, 'ask_user_question')
      frame = this.frame(session, call, 'ask_user_question', asked, QUESTIONS)
      settle = reply => {
        if (reply.type === 'deny') return questionError('ASK_CANCELLED', 'The person dismissed the questions')
        if (reply.type !== 'answers') return undefined
        return { answers: request.questions.map(question => answerOf(question, reply.answers)) }
      }
    }
    return this.race<QuestionsAnswer>(carrier, 'user-questions/request', request, frame, {
      settle,
      unanswered: () => Promise.reject(questionError('NO_PROVIDER', 'Nobody can answer the questions')),
      aborted: questionError('ASK_CANCELLED', 'The turn ended'),
    })
  }

  // No `parent_call`: a subagent of DSH's asks in a session of its own, and a call that a program
  // of `run_code` makes isn't a subagent's.
  private frame(session: string, call: string | undefined, name: string, args: Args, ask: Ask): HostDecision {
    return {
      session,
      id: this.id(),
      ...(call === undefined ? {} : { call }),
      tool_name: name,
      input: args,
      tool: toolOf(name, args),
      ask,
      beside: true,
    }
  }

  private id(): string {
    this.next += 1
    return `${Date.now().toString(36)}-${this.next}`
  }

  /**
   * Holds the decision for the phones while the window shows it too, and gives DSH the first
   * answer. `settle` puts a phone's reply in DSH's terms (an `Error` to throw), or none for one
   * that leaves it to the window; `unanswered` is what DSH gets when the window has nobody to
   * show it to and the phones leave it too.
   */
  private race<T>(
    carrier: object,
    name: string,
    request: { signal?: AbortSignal },
    frame: HostDecision,
    how: { settle: (reply: Reply) => T | Error | undefined; unanswered: () => Promise<T>; aborted: T | Error },
  ): Promise<T> {
    const own = new AbortController()
    const signal = request.signal === undefined ? own.signal : AbortSignal.any([request.signal, own.signal])
    const again = { ...request, signal }
    this.ours.add(again)
    let windowless = false
    const window = this.host.redispatch<T>(carrier, name, again, () => {
      windowless = true
      return new Promise<T>(() => {})
    })
    return new Promise<T>((resolve, reject) => {
      let done = false
      const finish = (outcome: T | Error, byPhone: boolean) => {
        if (done) return
        done = true
        this.waiting.delete(frame.id)
        request.signal?.removeEventListener('abort', onAbort)
        if (byPhone) own.abort()
        else this.host.send({ type: 'settled', session: frame.session, id: frame.id })
        if (outcome instanceof Error) reject(outcome)
        else resolve(outcome)
      }
      const onAbort = () => finish(how.aborted, false)
      request.signal?.addEventListener('abort', onAbort)
      window.then(
        outcome => finish(outcome, false),
        error => {
          // Aborted by the phone's answer, the window's dispatch fails: that answer stands.
          if (!own.signal.aborted) finish(error instanceof Error ? error : new Error(String(error)), false)
        },
      )
      this.waiting.set(frame.id, {
        frame,
        reply: reply => {
          const outcome = how.settle(reply)
          if (outcome !== undefined) return finish(outcome, true)
          if (reply.type === 'pass' && windowless) {
            how.unanswered().then(
              value => finish(value, false),
              error => finish(error, false),
            )
          }
        },
      })
      if (signal.aborted) return onAbort()
      this.host.send({ type: 'decision', ...frame })
    })
  }
}

/** What a tool names a decision of DSH's computer use by when the call doesn't say. */
const NAME_OF_APPROVAL = 'computer_use'

function questionArgs(question: QuestionItem): Args {
  return {
    id: question.id,
    question: question.question,
    ...(question.header === undefined ? {} : { header: question.header }),
    ...(question.options === undefined ? {} : { options: question.options }),
    ...(question.multiSelect ? { multi_select: true } : {}),
  }
}

/** The answer to `question` among a phone's, by its words; skipped when it has none. */
function answerOf(
  question: QuestionItem,
  answers: { question: string; picked?: string[]; text?: string }[],
): QuestionsAnswer['answers'][number] {
  const answer = answers.find(a => a.question === question.question)
  const text = answer?.text?.trim() ? answer.text : undefined
  // A single choice's text stands in place of the options; several choices take both.
  const selected = text !== undefined && !question.multiSelect ? [] : (answer?.picked ?? [])
  return { id: question.id, selected, ...(text === undefined ? {} : { custom: text }) }
}
