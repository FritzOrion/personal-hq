// What a device may ask. Everything it sends is checked here, once, and the rest of the service trusts these types.

type EditedField = { column: string; time: string; value: string | null; signature: string; base: string }
export type Edit = { table: string; id: string; fields: EditedField[] }
export type Erase = { table: string; id: string; time: string; seen: string; signature: string }
export type KeptKey = { table: string; id: string; column: string; time: string }

export type Push = { kind: 'edits'; items: Edit[] } | { kind: 'erases'; items: Erase[] }
export type SyncRequest = { epoch: string; mark: string; ask: Push | { kind: 'page'; since: number; limit: number } }
/** A page of kept values starts after the one `since` names, or at the first. */
export type KeptRequest = { kind: 'page'; since: KeptKey | null; limit: number } | { kind: 'remove'; keys: KeptKey[] }

/** A request the service turns down. The code goes to the device and the log, so it never holds anything the device sent. */
export class Refusal extends Error {
  readonly status: number
  readonly code: string

  constructor(status: number, code: string) {
    super(code)
    this.status = status
    this.code = code
  }
}

const NAME = /^[A-Za-z_][A-Za-z0-9_]{0,63}$/
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/
/** Milliseconds, a counter, then random digits. */
const TIME = /^\d{13}-\d{6}-[0-9a-f]{16}$/
/** The name of a sealed format, such as `hq1`, then text without spaces (docs/privacy/encryption-format.md). */
const SEALED = /^hqr?[1-9][0-9]*\.[!-~]+$/

const RULES = {
  epoch: { pattern: /^([0-9a-f]{32})?$/, refusal: 'badEpoch' },
  mark: { pattern: /^(\d{1,15}:[0-9a-f]{32})?$/, refusal: 'badMark' },
  table: { pattern: NAME, refusal: 'badTable' },
  id: { pattern: UUID, refusal: 'badID' },
  column: { pattern: NAME, refusal: 'badColumn' },
  time: { pattern: TIME, refusal: 'badTime' },
  signature: { pattern: /^[!-~]{1,200}$/, refusal: 'badSignature' },
}

type Input = Record<string, unknown>

export function parseSync(body: unknown): SyncRequest {
  const input = object(body, 'badRequest')
  const known = { epoch: text(input, 'epoch'), mark: text(input, 'mark') }
  switch (theOneOf(input, ['edits', 'erases', 'since'])) {
    case 'edits':
      return { ...known, ask: { kind: 'edits', items: unique(list(input.edits, edit, 'badEdits'), itemKey, 'repeatedItem') } }
    case 'erases':
      return { ...known, ask: { kind: 'erases', items: unique(list(input.erases, erase, 'badErases'), itemKey, 'repeatedItem') } }
    case 'since':
      return { ...known, ask: { kind: 'page', since: whole(input.since, 0, Number.MAX_SAFE_INTEGER, 'badSince'), limit: limit(input) } }
  }
}

export function parseKept(body: unknown): KeptRequest {
  const input = object(body, 'badRequest')
  switch (theOneOf(input, ['since', 'remove'])) {
    case 'since':
      return { kind: 'page', since: input.since === null ? null : keptKey(object(input.since, 'badSince')), limit: limit(input) }
    case 'remove':
      return { kind: 'remove', keys: list(input.remove, keptKey, 'badRemove') }
  }
}

function edit(input: Input): Edit {
  const fields = unique(list(input.fields, field, 'badFields'), ({ column }) => column, 'repeatedField')
  return { table: text(input, 'table'), id: text(input, 'id'), fields }
}

function field(input: Input): EditedField {
  const { value, base } = input
  // An item's ID syncs as it is. Anything else must be sealed, so a bug in the app can't put readable text here.
  if (value !== null && !matches(value, SEALED) && !matches(value, UUID)) throw new Refusal(400, 'badValue')
  if (!isTimeOrNone(base)) throw new Refusal(400, 'badBase')
  return { column: text(input, 'column'), time: text(input, 'time'), value, signature: text(input, 'signature'), base }
}

function erase(input: Input): Erase {
  return {
    table: text(input, 'table'),
    id: text(input, 'id'),
    time: text(input, 'time'),
    seen: seen(input.seen),
    signature: text(input, 'signature'),
  }
}

/** The exact text the device signed. Only its shortest spelling is taken, so everyone who reads it finds the same times. */
function seen(input: unknown): string {
  if (typeof input !== 'string') throw new Refusal(400, 'badSeen')
  const times = object(json(input, 'badSeen'), 'badSeen')
  const valid = Object.entries(times).every(([column, time]) => matches(column, NAME) && isTimeOrNone(time))
  if (!valid || JSON.stringify(times) !== input) throw new Refusal(400, 'badSeen')
  return input
}

function keptKey(input: Input): KeptKey {
  return { table: text(input, 'table'), id: text(input, 'id'), column: text(input, 'column'), time: text(input, 'time') }
}

const itemKey = ({ table, id }: { table: string; id: string }) => `${table}/${id}`
const limit = (input: Input) => whole(input.limit ?? 200, 1, 1000, 'badLimit')

/** Which of these the request holds. There must be one, so it's never unclear what was asked. */
function theOneOf<Kind extends string>(input: Input, kinds: Kind[]): Kind {
  const [kind, another] = kinds.filter((kind) => kind in input)
  if (kind === undefined || another !== undefined) throw new Refusal(400, 'badRequest')
  return kind
}

function text(input: Input, name: keyof typeof RULES): string {
  const value = input[name]
  const { pattern, refusal } = RULES[name]
  if (!matches(value, pattern)) throw new Refusal(400, refusal)
  return value
}

const matches = (input: unknown, pattern: RegExp): input is string => typeof input === 'string' && pattern.test(input)
const isTimeOrNone = (input: unknown): input is string => input === '' || matches(input, TIME)

function whole(input: unknown, least: number, most: number, refusal: string): number {
  if (typeof input !== 'number' || !Number.isSafeInteger(input) || input < least || input > most) throw new Refusal(400, refusal)
  return input
}

function list<One>(input: unknown, parse: (one: Input) => One, refusal: string): One[] {
  if (!Array.isArray(input)) throw new Refusal(400, refusal)
  return input.map((one) => parse(object(one, refusal)))
}

function unique<One>(all: One[], key: (one: One) => string, refusal: string): One[] {
  if (new Set(all.map(key)).size < all.length) throw new Refusal(400, refusal)
  return all
}

function object(input: unknown, refusal: string): Input {
  if (typeof input !== 'object' || input === null || Array.isArray(input)) throw new Refusal(400, refusal)
  return input as Input
}

/** JSON.parse quotes its input when it fails, so its own error goes no further. */
export function json(input: string, refusal: string): unknown {
  try {
    return JSON.parse(input)
  } catch {
    throw new Refusal(400, refusal)
  }
}
