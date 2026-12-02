#!/usr/bin/env node
// Generate Zig constants for dsh model-visible text (design §3.5, B15, B25b,
// B26, B27, B30, B31, B34, B35).
//
// Usage:
//   node scripts/gen_dsh_native_text.mjs \
//     --dsh-root /root/jsplug-proto/dsh \
//     --out src/harness/dsh_native/generated
//   node scripts/gen_dsh_native_text.mjs ... --check
//
// --dsh-root defaults to a POSIX path; on Windows pass it explicitly (the
// default would resolve under the current drive's root and fail loudly).
//
// Extraction is anchored to 1-based inclusive line ranges in the dsh checkout.
// Every generated string records its dsh-relative POSIX source path, line
// range, the LF-normalized whole-file SHA-256 at generation time
// (SOURCE_SHA256), and the SHA-256 of the extracted content (CONTENT_SHA256).
// CRLF is normalized before parsing and hashing, so a Windows checkout checks
// identically to a Linux one. Moving or changing any anchored source line
// changes the generated output, so --check fails instead of drifting.
//
// Conditional model-visible text is generated for the base dsh bundle defaults:
// packages/bundle/base/cordis.patch.yml sets sampleOverCapGlobResults=false;
// tool-bash defaults enableRunInBackground/promoteOnTimeout=true; no sandbox
// escalation modes are advertised without a confining backend.
//
// todo_write composes DESCRIPTION_PARALLEL because the base bundle sets
// allowParallelInProgress: true, and that is the description the reference
// deployment advertises (snapshots/session/todo-write also accepts two
// in_progress items). junclaw's executor accepts the same list. The
// single-in_progress template is anchored and byte-tested too, but the branch
// that throws it is unreachable while the deployment keeps parallel on.
//
// If the source checkout is unavailable, run this against the mirror image
// junclaw:full-dsh-test's /opt/dsh/node_modules instead (same relative paths).

import crypto from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'

const SYS = 'packages/core/system-prompt/src/index.ts'
const READ = 'packages/fs/tool-fs/src/read.ts'
const WRITE = 'packages/fs/tool-fs/src/write.ts'
const EDIT = 'packages/fs/tool-fs/src/edit.ts'
const READ_RENDER = 'packages/fs/tool-fs/src/read-render.ts'
const FS_ERROR = 'packages/fs/tool-fs/src/error.ts'
const BASH = 'packages/shell/tool-bash/src/index.ts'
const BASH_RENDER = 'packages/shell/tool-bash/src/render.ts'
const GREP = 'packages/fs/tool-fs-search/src/grep.ts'
const GLOB = 'packages/fs/tool-fs-search/src/glob.ts'
const SPILL_LOCAL = 'packages/spill/spill-local/src/index.ts'
const GOAL_TOOL = 'packages/goal/tool-goal/src/index.ts'
const GOAL_ROUND_PROMPT = 'packages/goal/goal-round-driver/src/prompt.ts'
const GOAL_WRAPUP = 'packages/goal/tool-goal/src/wrapup.ts'
const SUMMARIZER = 'packages/compaction/compaction-basic/src/summarizer.ts'
const PRUNER_CONFIG = 'packages/compaction/compaction-tool-result-pruner/src/config.ts'
const USER_APPROVAL = 'packages/interaction/user-approval/src/index.ts'
const CORE_TOOLS = 'packages/core/tools/src/index.ts'
const PIPELINE = 'packages/core/tools/src/pipeline.ts'
const TOOL_ASK_USER = 'packages/interaction/tool-ask-user/src/index.ts'
const TOOL_ASK_USER_TIMED = 'packages/interaction/tool-ask-user/src/timed.ts'
const PLAN_MODE = 'packages/plan/plan-mode/src/index.ts'
const TOOL_TODO = 'packages/todo/tool-todo/src/index.ts'
const BASE_BUNDLE = 'packages/bundle/base/cordis.patch.yml'

// Files whose semantics or defaults shape the generated text without yielding a
// string constant of their own. Their hashes still gate --check.
const SUPPORTING_SOURCES = [
  ['packages/core/tools/src/schema.ts', 'parameter DSL to JSON Schema compiler semantics'],
  ['packages/core/tools/src/presentation.ts', 'tool presentation vocabulary'],
  [BASE_BUNDLE, 'deployment defaults for conditional text and the plan:policy section'],
  ['packages/subprocess/subprocess/src/types.ts', 'DSH_ENV_PREFIX used by the bash description'],
]

function parseArgs(argv) {
  const args = { check: false }
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === '--check') {
      args.check = true
    } else if (arg === '--dsh-root' || arg === '--out') {
      const value = argv[++i]
      if (value === undefined) throw new Error(`${arg} needs a value`)
      args[arg.slice(2)] = value
    } else if (arg.startsWith('--dsh-root=') || arg.startsWith('--out=')) {
      const [key, ...rest] = arg.slice(2).split('=')
      args[key] = rest.join('=')
    } else {
      throw new Error(`unknown argument: ${arg}`)
    }
  }
  return args
}

function sha256hex(data) {
  return crypto.createHash('sha256').update(data).digest('hex')
}

// A literal entry: extract every string literal in the inclusive line range and
// concatenate them, or pick one by index. `subs` maps template expressions
// (without `${}`) to their generated value.
function E(id, file, start, end, opts = {}) {
  return { id, file, start, end, ...opts }
}

// Entry whose value is composed from several anchored literals; the recorded
// range covers every contributing line and CONTENT_SHA256 hashes the result.
function C(id, file, start, end, value) {
  const source = readSource(file)
  return { id, file, start, end, value, source_sha256: source.sha, content_sha256: sha256hex(Buffer.from(value, 'utf8')) }
}

// Model-visible literals that dsh 0.2.2-rc.1 changed or removed but junclaw
// still needs. Each entry keeps the dsh-v0.2.1-rc.2 text verbatim and records
// the rc.2 file/range as provenance; the value is literal, so generation stays
// identical against any dsh checkout and `--check` still gates the output.
//
// Deviation: B-6 not followed (fs-observation-policy stays enabled in junclaw,
// so the default-policy parenthetical remains accurate);
// dsh-v0.2.1-rc.2 packages/fs/tool-fs/src/write.ts:68-70 and
// packages/fs/tool-fs/src/edit.ts:82 (dsh-v0.2.1-rc.2 687f282e).
// Deviation: junclaw has no `tool:jobs` prompt section, so the promoted-call
// hand-off guidance (and the newline that separates it from the marker) stays;
// dsh-v0.2.1-rc.2 packages/shell/tool-bash/src/render.ts:81-83 (687f282e).
// Deviation: the rc.1 exit_plan_mode condition change is outside section B;
// junclaw keeps the distinct "requires a calling agent" failure;
// dsh-v0.2.1-rc.2 packages/plan/plan-mode/src/index.ts:300 (687f282e).
function pinned(id, file, start, end, value, sourceSha256) {
  return { id, file, start, end, value, source_sha256: sourceSha256, content_sha256: sha256hex(Buffer.from(value, 'utf8')) }
}

const RC2_WRITE_SHA = '87287ca7774af83f8c4841a78bfcfe213c684d172648c7b108a0539d5c674d47'
const RC2_EDIT_SHA = '2602b2482f5234ab26cddf656cbe0020b53dc69a36bb8a835b57a55ed23a2055'
const RC2_BASH_RENDER_SHA = 'bfb17540c1902fc0a996ea3833f2a1df18a13cf0c764d1a3f50d11d3f733aedb'
const RC2_PLAN_MODE_SHA = '748199b16bd9c93b6eda926b0af8c72405585037a5f88cadb290857d0af5b69f'

// A YAML literal block scalar (`section: |`). The base bundle's plan guidance
// is the deployment-owned plan:policy text; YAML clip chomping keeps one
// trailing newline, and dsh does not trim section text before joining.
function yamlBlockScalar(id, file, declLine, endLine) {
  const source = readSource(file)
  const decl = /^(\s*)section:\s*\|\s*$/.exec(source.lines[declLine - 1] ?? '')
  if (decl === null) throw new Error(`${file}:${declLine}: expected a 'section: |' line`)
  const content = []
  let indent = -1
  for (let line = declLine + 1; line <= endLine; line++) {
    const raw = source.lines[line - 1]
    if (raw.trim() === '') {
      content.push('')
      continue
    }
    if (indent === -1) indent = raw.length - raw.trimStart().length
    if (indent <= decl[1].length) throw new Error(`${file}:${line}: block scalar is not indented under section`)
    if (!raw.startsWith(' '.repeat(indent))) throw new Error(`${file}:${line}: inconsistent block indentation`)
    content.push(raw.slice(indent))
  }
  if (indent === -1) throw new Error(`${file}:${declLine}-${endLine}: empty block scalar`)
  return C(id, file, declLine, endLine, content.join('\n') + '\n')
}

function zigLiteral(value) {
  let out = '"'
  for (const ch of value) {
    const cp = ch.codePointAt(0)
    if (ch === '\\') out += '\\\\'
    else if (ch === '"') out += '\\"'
    else if (ch === '\n') out += '\\n'
    else if (ch === '\r') out += '\\r'
    else if (ch === '\t') out += '\\t'
    else if (cp < 0x20 || cp === 0x7f) out += '\\x' + cp.toString(16).padStart(2, '0')
    else out += ch
  }
  return out + '"'
}

const sources = new Map()

function readSource(rel) {
  if (!sources.has(rel)) {
    // path.join keeps the checkout path native; the dsh-relative key stays
    // POSIX because it is also the generated provenance identifier.
    const abs = path.join(dshRoot, rel)
    let buf
    try {
      buf = fs.readFileSync(abs)
    } catch (error) {
      throw new Error(`cannot read dsh source ${abs}: ${error.message}`)
    }
    // Normalize CRLF so a Windows (autocrlf) checkout parses and hashes like
    // the LF checkout the generated files were recorded from.
    const text = buf.toString('utf8').replaceAll('\r\n', '\n')
    sources.set(rel, {
      lines: text.split('\n'),
      sha: sha256hex(text),
    })
  }
  return sources.get(rel)
}

function skipQuoted(text, start, where) {
  const quote = text[start]
  let i = start + 1
  while (i < text.length) {
    if (text[i] === '\\') {
      i += 2
      continue
    }
    if (text[i] === quote) return i + 1
    if (quote === '`' && text[i] === '$' && text[i + 1] === '{') {
      i = findMatchingBrace(text, i + 1, where) + 1
      continue
    }
    i++
  }
  throw new Error(`${where}: unterminated quoted text`)
}

function findMatchingBrace(text, openIndex, where) {
  let depth = 0
  let i = openIndex
  while (i < text.length) {
    const ch = text[i]
    if (ch === "'" || ch === '"' || ch === '`') {
      i = skipQuoted(text, i, where)
      continue
    }
    if (ch === '{') depth++
    else if (ch === '}') {
      depth--
      if (depth === 0) return i
    }
    i++
  }
  throw new Error(`${where}: unterminated interpolation`)
}

function parseLiteral(text, start, subs, where) {
  const quote = text[start]
  let out = ''
  let i = start + 1
  while (i < text.length) {
    const ch = text[i]
    if (ch === '\\') {
      const esc = text[i + 1]
      if (esc === undefined) throw new Error(`${where}: dangling escape`)
      if (esc === '\n') {
        i += 2
        continue
      }
      if (esc === 'n') out += '\n'
      else if (esc === 'r') out += '\r'
      else if (esc === 't') out += '\t'
      else if (esc === 'b') out += '\b'
      else if (esc === 'f') out += '\f'
      else if (esc === 'v') out += '\v'
      else if (esc === '0') out += '\0'
      else if (esc === '\\' || esc === "'" || esc === '"' || esc === '`' || esc === '$') out += esc
      else if (esc === 'x') {
        const hex = text.slice(i + 2, i + 4)
        if (!/^[0-9a-fA-F]{2}$/.test(hex)) throw new Error(`${where}: bad \\x escape`)
        out += String.fromCodePoint(parseInt(hex, 16))
        i += 4
        continue
      } else if (esc === 'u') {
        if (text[i + 2] === '{') {
          const close = text.indexOf('}', i + 3)
          if (close === -1) throw new Error(`${where}: bad \\u{} escape`)
          out += String.fromCodePoint(parseInt(text.slice(i + 3, close), 16))
          i = close + 1
          continue
        }
        const hex = text.slice(i + 2, i + 6)
        if (!/^[0-9a-fA-F]{4}$/.test(hex)) throw new Error(`${where}: bad \\u escape`)
        out += String.fromCodePoint(parseInt(hex, 16))
        i += 6
        continue
      } else {
        throw new Error(`${where}: unsupported escape \\${esc}`)
      }
      i += 2
      continue
    }
    if (quote === '`' && ch === '$' && text[i + 1] === '{') {
      const close = findMatchingBrace(text, i + 1, where)
      const expr = text.slice(i + 2, close).trim()
      if (!Object.hasOwn(subs, expr)) throw new Error(`${where}: no substitution for \${${expr}}`)
      out += subs[expr]
      i = close + 1
      continue
    }
    if (ch === quote) return { value: out, next: i + 1 }
    out += ch
    i++
  }
  throw new Error(`${where}: unterminated ${quote} literal`)
}

function scanLiterals(text, subs, where) {
  const out = []
  let i = 0
  while (i < text.length) {
    const ch = text[i]
    if (ch === '/' && text[i + 1] === '/') {
      const nl = text.indexOf('\n', i)
      i = nl === -1 ? text.length : nl + 1
      continue
    }
    if (ch === '/' && text[i + 1] === '*') {
      const close = text.indexOf('*/', i + 2)
      if (close === -1) throw new Error(`${where}: unterminated comment`)
      i = close + 2
      continue
    }
    if (ch === "'" || ch === '"' || ch === '`') {
      const parsed = parseLiteral(text, i, subs, where)
      out.push(parsed.value)
      i = parsed.next
      continue
    }
    i++
  }
  return out
}

function extract(entry) {
  if (entry.value !== undefined) return entry
  const source = readSource(entry.file)
  if (!Number.isInteger(entry.start) || !Number.isInteger(entry.end)
    || entry.start < 1 || entry.end < entry.start || entry.end > source.lines.length) {
    throw new Error(`${entry.file}:${entry.start}-${entry.end}: line range out of bounds`)
  }
  const where = `${entry.file}:${entry.start}-${entry.end} (${entry.id})`
  const text = source.lines.slice(entry.start - 1, entry.end).join('\n')
  const literals = scanLiterals(text, entry.subs ?? {}, where)
  if (literals.length === 0) throw new Error(`${where}: no string literal found`)
  let picked = literals
  if (Array.isArray(entry.pick)) {
    picked = entry.pick.map((index) => {
      if (literals[index] === undefined) throw new Error(`${where}: pick ${index} out of range (${literals.length})`)
      return literals[index]
    })
  } else if (entry.pick !== undefined) {
    picked = [literals[entry.pick]]
    if (picked[0] === undefined) throw new Error(`${where}: pick ${entry.pick} out of range (${literals.length})`)
  }
  const value = picked.join(entry.join ?? '')
  return {
    id: entry.id,
    file: entry.file,
    start: entry.start,
    end: entry.end,
    value,
    source_sha256: source.sha,
    content_sha256: sha256hex(Buffer.from(value, 'utf8')),
  }
}

// Extract one integer option from an object literal. The manifest hashes the
// decimal digits; generated Zig constants carry them as u32.
function extractNumber(entry) {
  const source = readSource(entry.file)
  if (!Number.isInteger(entry.start) || !Number.isInteger(entry.end)
    || entry.start < 1 || entry.end < entry.start || entry.end > source.lines.length) {
    throw new Error(`${entry.file}:${entry.start}-${entry.end}: line range out of bounds`)
  }
  const where = `${entry.file}:${entry.start}-${entry.end} (${entry.id})`
  const pattern = new RegExp(`^\\s*${entry.key}:\\s*(\\d+),?\\s*$`)
  for (let line = entry.start; line <= entry.end; line++) {
    const match = source.lines[line - 1].match(pattern)
    if (match === null) continue
    const value = match[1]
    return {
      id: entry.id,
      file: entry.file,
      start: line,
      end: line,
      value,
      source_sha256: source.sha,
      content_sha256: sha256hex(Buffer.from(value, 'utf8')),
    }
  }
  throw new Error(`${where}: no numeric literal for ${entry.key}`)
}

function header(concern, refs = 'B15, B25b') {
  return [
    '//! Generated by scripts/gen_dsh_native_text.mjs from the dsh checkout.',
    '//! Do not edit by hand: run the generator; `--check` rejects drift.',
    `//! Concern: ${concern} (design §3.5, ${refs}).`,
    '//! Source paths are dsh-relative POSIX identifiers (provenance only); the',
    '//! model-facing strings keep dsh\'s LF newlines on every platform.',
    '',
  ].join('\n')
}

const records = []

function record(ext, expr) {
  records.push({
    id: ext.id,
    path: ext.file,
    line_start: ext.start,
    line_end: ext.end,
    source_sha256: ext.source_sha256,
    content_sha256: ext.content_sha256,
    expr,
  })
}

function moduleConst(module, name, ext) {
  record(ext, `${module}.${name}`)
  return `pub const ${name} = ${zigLiteral(ext.value)};\n`
}

function structConst(module, structName, name, ext) {
  record(ext, `${module}.${structName}.${name}`)
  return `    pub const ${name} = ${zigLiteral(ext.value)};\n`
}

// Numeric constants have no Zig string constant to point the manifest at, so
// the root Source.content is the decimal literal itself.
function numberConst(name, ext) {
  record(ext, zigLiteral(ext.value))
  return `    pub const ${name}: u32 = ${ext.value};\n`
}

// ---------------------------------------------------------------------------
// Manifest

const sysEntries = [
  E('identity_text', SYS, 519, 519),
  E('persona_prefix_section', SYS, 248, 248),
  E('persona_suffix_section', SYS, 251, 251),
  E('persona_prefix_default', SYS, 526, 526),
  E('persona_suffix_default', SYS, 531, 531),
  E('tool_order_rest', SYS, 260, 260),
  E('read_prompt', READ, 73, 73),
  pinned('write_prompt', WRITE, 68, 70,
    'Read an existing file before overwriting it with write (the default fs-observation-policy requires it)'
      + ' and prefer edit for targeted changes.',
    RC2_WRITE_SHA),
  pinned('edit_prompt', EDIT, 82, 82,
    'Read a file before editing it (the default fs-observation-policy requires it), unless you just created or edited it in this session.',
    RC2_EDIT_SHA),
  E('glob_prompt', GLOB, 317, 317),
  E('grep_prompt', GREP, 281, 281),
  E('bash_prompt', BASH, 294, 294),
]

const tools = [
  {
    module: 'read',
    file: READ,
    name: E('read.name', READ, 70, 70),
    description: E('read.description', READ, 76, 76),
    schemaRange: [77, 81],
    params: [
      { name: 'file_path', type: 'string', required: true, desc: E('read.file_path.description', READ, 78, 78, { pick: [1] }) },
      { name: 'offset', type: 'number', required: false, desc: E('read.offset.description', READ, 79, 79, { pick: [1] }) },
      { name: 'limit', type: 'number', required: false, desc: E('read.limit.description', READ, 80, 80, { pick: [1], subs: { 'caps.limit': '2000' } }) },
    ],
  },
  {
    module: 'write',
    file: WRITE,
    name: E('write.name', WRITE, 65, 65),
    description: E('write.description', WRITE, 71, 71),
    schemaRange: [72, 78],
    params: [
      { name: 'file_path', type: 'string', required: true, desc: E('write.file_path.description', WRITE, 75, 76, { pick: [0, 1] }) },
      { name: 'content', type: 'string', required: true, desc: E('write.content.description', WRITE, 78, 78, { pick: [1] }) },
    ],
  },
  {
    module: 'edit',
    file: EDIT,
    name: E('edit.name', EDIT, 78, 78),
    description: E('edit.description', EDIT, 84, 84),
    schemaRange: [85, 93],
    params: [
      { name: 'file_path', type: 'string', required: true, desc: E('edit.file_path.description', EDIT, 88, 89, { pick: [0, 1] }) },
      { name: 'old_string', type: 'string', required: true, desc: E('edit.old_string.description', EDIT, 91, 91, { pick: [1] }) },
      { name: 'new_string', type: 'string', required: true, desc: E('edit.new_string.description', EDIT, 92, 92, { pick: [1] }) },
      { name: 'replace_all', type: 'boolean', required: false, desc: E('edit.replace_all.description', EDIT, 93, 93, { pick: [1] }) },
    ],
  },
  {
    module: 'bash',
    file: BASH,
    name: E('bash.name', BASH, 415, 415),
    description: E('bash.description', BASH, 122, 130, { subs: { DSH_ENV_PREFIX: 'DSH_' } }),
    schemaRange: [417, 434],
    params: [
      { name: 'description', type: 'string', required: true, desc: E('bash.description_param.description', BASH, 421, 423, { pick: [0, 1, 2] }) },
      { name: 'command', type: 'string', required: true, desc: E('bash.command.description', BASH, 425, 425, { pick: [1] }) },
      { name: 'timeoutMs', type: 'number', required: false, desc: E('bash.timeoutMs.description', BASH, 429, 429) },
      { name: 'workdir', type: 'string', required: false, desc: E('bash.workdir.description', BASH, 432, 432, { pick: [1] }) },
      { name: 'run_in_background', type: 'boolean', required: false, desc: E('bash.run_in_background.description', BASH, 434, 434, { pick: [1] }) },
    ],
  },
  {
    module: 'grep',
    file: GREP,
    name: E('grep.name', GREP, 278, 278),
    description: E('grep.description', GREP, 284, 285, { subs: { 'caps.maxMatches': '250' } }),
    schemaRange: [286, 290],
    params: [
      { name: 'pattern', type: 'string', required: true, desc: E('grep.pattern.description', GREP, 287, 287, { pick: [1] }) },
      { name: 'path', type: 'string', required: false, desc: E('grep.path.description', GREP, 288, 288, { pick: [1] }) },
      { name: 'include', type: 'string', required: false, desc: E('grep.include.description', GREP, 289, 289, { pick: [1] }) },
    ],
  },
  {
    module: 'glob',
    file: GLOB,
    name: E('glob.name', GLOB, 314, 314),
    description: E('glob.description', GLOB, 320, 322, {
      subs: { 'caps.maxResults': '100', overCapDescription: 'keeps the first paths' },
    }),
    schemaRange: [323, 331],
    params: [
      { name: 'pattern', type: 'string', required: true, desc: E('glob.pattern.description', GLOB, 327, 328, { pick: [0, 1] }) },
      { name: 'path', type: 'string', required: false, desc: E('glob.path.description', GLOB, 330, 330, { pick: [1] }) },
    ],
  },
  {
    module: 'get_goal',
    file: GOAL_TOOL,
    name: E('get_goal.name', GOAL_TOOL, 197, 197),
    description: E('get_goal.description', GOAL_TOOL, 56, 56),
    schemaRange: [199, 199],
    params: [],
  },
  {
    module: 'create_goal',
    file: GOAL_TOOL,
    name: E('create_goal.name', GOAL_TOOL, 209, 209),
    description: E('create_goal.description', GOAL_TOOL, 51, 54),
    schemaRange: [211, 221],
    params: [
      { name: 'objective', type: 'string', required: true, desc: E('create_goal.objective.description', GOAL_TOOL, 212, 215, { pick: [1] }) },
      { name: 'max_goal_rounds', type: 'number', required: false, desc: E('create_goal.max_goal_rounds.description', GOAL_TOOL, 217, 220, { pick: [1] }) },
    ],
  },
  {
    module: 'update_goal',
    file: GOAL_TOOL,
    name: E('update_goal.name', GOAL_TOOL, 236, 236),
    description: E('update_goal.description', GOAL_TOOL, 237, 237),
    schemaRange: [238, 254],
    params: [
      { name: 'goal_id', type: 'string', required: true, desc: E('update_goal.goal_id.description', GOAL_TOOL, 239, 239, { pick: [1] }) },
      { name: 'revision', type: 'number', required: true, desc: E('update_goal.revision.description', GOAL_TOOL, 240, 240, { pick: [1] }) },
      {
        name: 'action',
        type: 'string',
        required: true,
        enum: ['edit', 'pause', 'resume', 'complete', 'blocked'],
        desc: E('update_goal.action.description', GOAL_TOOL, 241, 247, { pick: [1, 2] }),
      },
      { name: 'objective', type: 'string', required: false, desc: E('update_goal.objective.description', GOAL_TOOL, 248, 248, { pick: [1] }) },
      { name: 'max_goal_rounds', type: 'number', required: false, desc: E('update_goal.max_goal_rounds.description', GOAL_TOOL, 249, 249, { pick: [1] }) },
      { name: 'blocked_reason', type: 'string', required: false, desc: E('update_goal.blocked_reason.description', GOAL_TOOL, 250, 253, { pick: [1] }) },
    ],
  },
  {
    module: 'exit_plan_mode',
    file: PLAN_MODE,
    name: E('exit_plan_mode.name', PLAN_MODE, 70, 70),
    description: E('exit_plan_mode.description', PLAN_MODE, 87, 90),
    schemaRange: [315, 317],
    params: [
      { name: 'plan', type: 'string', required: true, desc: E('exit_plan_mode.plan.description', PLAN_MODE, 316, 316, { pick: [1] }) },
    ],
  },
]

// Goal prompt/wrap-up text: <goal_round> is one template literal; wrap-up uses
// JS string concatenation, so its exact final text is composed from anchored
// pieces plus the shared heading and grounding constants.
function goalRenderEntries() {
  const heading = extract(E('goal.wrapup_heading', GOAL_WRAPUP, 18, 18, {
    subs: { 'JSON.stringify(objective)': '{s}' },
  })).value
  const grounding = extract(E('goal.wrapup_grounding', GOAL_WRAPUP, 5, 7)).value
  const complete = extract(E('goal.complete_open', GOAL_WRAPUP, 20, 20)).value
    + heading
    + extract(E('goal.complete_body', GOAL_WRAPUP, 22, 24)).value
    + grounding
    + extract(E('goal.complete_tail', GOAL_WRAPUP, 26, 27)).value
    + extract(E('goal.complete_close', GOAL_WRAPUP, 28, 28)).value
  const blocked = extract(E('goal.blocked_open', GOAL_WRAPUP, 29, 29)).value
    + heading
    + extract(E('goal.blocked_reason', GOAL_WRAPUP, 31, 31, {
      subs: { 'JSON.stringify(blockedReason)': '{s}' },
    })).value
    + extract(E('goal.blocked_body', GOAL_WRAPUP, 32, 35)).value
    + grounding
    + extract(E('goal.blocked_tail', GOAL_WRAPUP, 37, 38)).value
    + extract(E('goal.blocked_close', GOAL_WRAPUP, 39, 39)).value
  return [
    E('goal.round_prompt', GOAL_ROUND_PROMPT, 15, 24, {
      subs: { 'JSON.stringify(goal.objective)': '{s}', 'round': '{d}', 'goal.maxGoalRounds': '{d}' },
    }),
    C('goal.complete_wrapup', GOAL_WRAPUP, 18, 28, complete),
    C('goal.blocked_wrapup', GOAL_WRAPUP, 18, 39, blocked),
  ]
}

const renderGroups = [
  {
    name: 'read',
    consts: [
      E('read.line_truncated', READ_RENDER, 70, 70, {
        subs: { 'line.substring(0, maxLineLength)': '{s}', maxLineLength: '{d}' },
      }),
      E('read.out_of_range', READ_RENDER, 102, 102, {
        pick: [0], subs: { 'request.offset': '{d}', displayPath: '{s}', 'acc.totalLines': '{d}' },
      }),
      E('read.capped_footer', READ_RENDER, 176, 176, {
        subs: { 'outcome.offset': '{d}', endLine: '{d}', 'endLine + 1': '{d}' },
      }),
      E('read.showing_footer', READ_RENDER, 178, 178, {
        subs: {
          'outcome.offset': '{d}', endLine: '{d}', 'outcome.totalLines': '{d}', 'endLine + 1': '{d}',
        },
      }),
      E('read.eof_footer', READ_RENDER, 180, 180, { subs: { 'outcome.totalLines': '{d}' } }),
      E('read.envelope', READ_RENDER, 185, 189, { subs: { displayPath: '{s}', body: '{s}' } }),
      E('read.error_positive_integer', READ, 44, 44, { subs: { name: '{s}' } }),
      E('read.error_limit_max', READ, 59, 59, { subs: { maxLimit: '{d}' } }),
    ],
  },
  {
    name: 'write',
    consts: [
      E('write.created_verb', WRITE, 37, 37, { pick: 1 }),
      E('write.updated_verb', WRITE, 37, 37, { pick: 2 }),
      E('write.output_envelope', WRITE, 38, 42, { subs: { displayPath: '{s}', verb: '{s}' } }),
    ],
  },
  {
    name: 'edit',
    consts: [
      E('edit.success_all', EDIT, 67, 67, { subs: { displayPath: '{s}' } }),
      E('edit.success_single', EDIT, 68, 68, { subs: { displayPath: '{s}' } }),
      E('edit.error_empty_path', EDIT, 48, 48),
      E('edit.error_empty_old', EDIT, 49, 49),
      E('edit.error_equal', EDIT, 50, 50),
      E('edit.error_not_observed', FS_ERROR, 33, 33, { subs: { displayPath: '{s}' } }),
      E('edit.error_stale_suffix', FS_ERROR, 39, 39, { subs: { 'error.message': '{s}' } }),
    ],
  },
  {
    name: 'grep',
    consts: [
      E('grep.header_truncated', GREP, 219, 219, { subs: { 'retained.kept': '{d}', 'retained.seen': '{d}' } }),
      E('grep.header_found', GREP, 220, 220, { subs: { 'retained.seen': '{d}', 'matchNoun(retained.seen)': '{s}' } }),
      E('grep.match_singular', GREP, 183, 183, { pick: 0 }),
      E('grep.match_plural', GREP, 183, 183, { pick: 1 }),
      E('grep.recovery_saved', GREP, 224, 224, {
        subs: { 'spillRef.locator': '{s}', 'spillRef.retrievalHint': '{s}' },
      }),
      E('grep.recovery_unsaved', GREP, 225, 225),
      E('grep.no_matches', GREP, 231, 231),
    ],
  },
  {
    name: 'glob',
    consts: [
      E('glob.no_files', GLOB, 247, 247),
      E('glob.sampled_basis', GLOB, 231, 231, { subs: { 'sample.shown': '{d}', 'sample.total': '{d}' } }),
      E('glob.narrow_hint', GLOB, 232, 232, { pick: 0 }),
      E('glob.recovery_saved', GLOB, 240, 240, {
        subs: { 'spillRef.locator': '{s}', 'spillRef.retrievalHint': '{s}' },
      }),
      E('glob.recovery_unsaved', GLOB, 241, 241),
      E('glob.page', GLOB, 242, 242, {
        subs: { body: '{s}', 'items.length': '{d}', seen: '{d}', basis: '{s}', recovery: '{s}' },
      }),
    ],
  },
  {
    name: 'bash',
    consts: [
      E('bash.output_truncated', BASH_RENDER, 14, 14, {
        subs: { 'output.text': '{s}', "output.spillPath ?? '(unavailable)'": '{s}' },
      }),
      E('bash.stderr_section', BASH_RENDER, 39, 39, { subs: { err: '{s}' } }),
      E('bash.no_output', BASH_RENDER, 41, 41),
      E('bash.timed_out', BASH_RENDER, 53, 53, { subs: { 'result.timeoutMs': '{d}' } }),
      E('bash.stopped', BASH_RENDER, 56, 56, { subs: { 'result.stopped': '{s}' } }),
      E('bash.killed_by_signal', BASH_RENDER, 58, 58, { subs: { 'result.signal': '{s}' } }),
      E('bash.exit_code', BASH_RENDER, 60, 60, { subs: { 'result.exitCode': '{d}' } }),
      // rc.1 dropped the hand-off sentence and its trailing newline; the pinned
      // pair keeps both (see the deviation table above).
      pinned('bash.promoted', BASH_RENDER, 81, 81,
        '{s}[still running after {d}ms; moved to background job {s}]\n',
        RC2_BASH_RENDER_SHA),
      pinned('bash.promoted_hint', BASH_RENDER, 82, 83,
        'The command keeps running in the background. You will be notified when it finishes; '
          + 'read newer output with job_output, stop it with job_kill.',
        RC2_BASH_RENDER_SHA),
      E('bash.lossy_notice', BASH_RENDER, 106, 106, {
        subs: { "spillPaths.length > 0 ? spillPaths.join(', ') : '(unavailable)'": '{s}' },
      }),
      E('bash.sandbox_runner_failed', BASH_RENDER, 109, 109, { subs: { 'sandbox.mode': '{s}' } }),
    ],
  },
  {
    name: 'spill',
    consts: [
      E('spill.retrieval_hint', SPILL_LOCAL, 160, 160),
    ],
  },
  {
    name: 'goal',
    consts: goalRenderEntries,
  },
  {
    name: 'todo_write',
    consts: [
      E('todo_write.success', TOOL_TODO, 227, 227, {
        subs: {
          'value.counts.pending': '{d}',
          'value.counts.inProgress': '{d}',
          'value.counts.completed': '{d}',
        },
      }),
      E('todo_write.error_empty_content', TOOL_TODO, 127, 127, {
        subs: { index: '{d}' },
      }),
      E('todo_write.error_duplicate_content', TOOL_TODO, 130, 130, {
        subs: { 'JSON.stringify(content)': '{s}', index: '{d}' },
      }),
      E('todo_write.error_requires_agent', TOOL_TODO, 235, 235),
      // The base deployment keeps allowParallelInProgress: true, so this
      // template is anchored and byte-tested but unreachable at runtime.
      E('todo_write.error_single_in_progress', TOOL_TODO, 137, 137, {
        subs: { active: '{d}' },
      }),
    ],
  },
]

// Numeric pruner defaults are extracted from the DEFAULTS object literal.
const compactionNumberEntries = [
  { id: 'compaction.prune_threshold_chars', file: PRUNER_CONFIG, start: 10, end: 14, key: 'thresholdChars' },
  { id: 'compaction.prune_head_chars', file: PRUNER_CONFIG, start: 10, end: 14, key: 'headChars' },
  { id: 'compaction.prune_tail_chars', file: PRUNER_CONFIG, start: 10, end: 14, key: 'tailChars' },
]

// ---------------------------------------------------------------------------
// Generation

function sectionOrders() {
  const source = readSource(SYS)
  const out = []
  for (let line = 189; line <= 229; line++) {
    const match = source.lines[line - 1].match(/^\s*([A-Z][A-Z0-9_]*):\s*(-?\d+),/)
    if (match === null) continue
    out.push({ name: match[1], value: match[2], line, source_sha256: source.sha })
  }
  if (out.length === 0) throw new Error(`${SYS}: no section orders found`)
  return out
}

function buildInputSchema(tool) {
  const properties = {}
  const required = []
  for (const param of tool.params) {
    const ext = extract(param.desc)
    properties[param.name] = { type: param.type, description: ext.value }
    if (param.enum !== undefined) properties[param.name].enum = param.enum
    if (param.required) required.push(param.name)
  }
  const schema = { type: 'object', properties }
  if (required.length > 0) schema.required = required
  return JSON.stringify(schema)
}

function generateSystemPrompt() {
  let out = header('system prompt identity, deployment persona slots, section order, tool guidance')
  out += '\n'
  for (const entry of sysEntries) {
    out += moduleConst('system_prompt', entry.id, extract(entry))
  }
  // Deployment-owned plan:policy text from the base bundle, appended while plan
  // mode is active (PLAN_POLICY order below).
  out += moduleConst('system_prompt', 'plan_policy_text',
    yamlBlockScalar('plan_policy_text', BASE_BUNDLE, 351, 362))
  const orders = sectionOrders()
  out += '\npub const section_orders = struct {\n'
  for (const order of orders) out += `    pub const ${order.name}: i32 = ${order.value};\n`
  out += '};\n\n'
  out += '// SOURCE_SHA256 and line ranges for the section-order numbers above.\n'
  out += 'pub const SectionOrderSource = struct {\n'
  out += '    name: []const u8,\n'
  out += '    line_start: u32,\n'
  out += '    line_end: u32,\n'
  out += '    /// SOURCE_SHA256: LF-normalized whole-file hash at generation time.\n'
  out += '    source_sha256: []const u8,\n'
  out += '};\n\n'
  out += 'pub const section_order_sources = [_]SectionOrderSource{\n'
  for (const order of orders) {
    out += `    .{ .name = ${zigLiteral(order.name)}, .line_start = ${order.line}, .line_end = ${order.line}, .source_sha256 = ${zigLiteral(order.source_sha256)} },\n`
  }
  out += '};\n'
  return out
}

function generateToolSchemas() {
  let out = header('tool name, description and inputSchema JSON for read/write/edit/bash/grep/glob/exit_plan_mode/todo_write', 'B15, B25b, B35')
  for (const tool of tools) {
    out += `\npub const ${tool.module} = struct {\n`
    out += structConst('tool_schemas', tool.module, 'name', extract(tool.name))
    out += structConst('tool_schemas', tool.module, 'description', extract(tool.description))
    const schema = buildInputSchema(tool)
    const source = readSource(tool.file)
    const schemaExt = {
      id: `${tool.module}.input_schema_json`,
      file: tool.file,
      start: tool.schemaRange[0],
      end: tool.schemaRange[1],
      value: schema,
      source_sha256: source.sha,
      content_sha256: sha256hex(Buffer.from(schema, 'utf8')),
    }
    out += structConst('tool_schemas', tool.module, 'input_schema_json', schemaExt)
    out += '};\n'
  }
  // todo_write's nested item schema is beyond the flat parameter DSL, so its
  // JSON is composed here. The description uses DESCRIPTION_PARALLEL (see the
  // todo policy note at the top of this file).
  const todoHead = extract(E('todo_write.head', TOOL_TODO, 85, 87)).value
  const todoParallel = extract(E('todo_write.parallel_clause', TOOL_TODO, 89, 90)).value
  const todoTail = extract(E('todo_write.tail', TOOL_TODO, 95, 95)).value
  const todoDescription = C('todo_write.description', TOOL_TODO, 85, 95, todoHead + todoParallel + todoTail)
  const todoSchema = JSON.stringify({
    type: 'object',
    properties: {
      todos: {
        type: 'array',
        description: extract(E('todo_write.todos.description', TOOL_TODO, 180, 180)).value,
        items: {
          type: 'object',
          additionalProperties: false,
          properties: {
            content: {
              type: 'string',
              description: extract(E('todo_write.content.description', TOOL_TODO, 185, 185, { pick: [1] })).value,
            },
            status: {
              type: 'string',
              description: extract(E('todo_write.status.description', TOOL_TODO, 190, 190)).value,
              enum: ['pending', 'in_progress', 'completed'],
            },
          },
          required: ['content', 'status'],
        },
      },
    },
    required: ['todos'],
  })
  out += '\npub const todo_write = struct {\n'
  out += structConst('tool_schemas', 'todo_write', 'name',
    C('todo_write.name', TOOL_TODO, 174, 174, 'todo_write'))
  out += structConst('tool_schemas', 'todo_write', 'description', todoDescription)
  out += structConst('tool_schemas', 'todo_write', 'input_schema_json', {
    id: 'todo_write.input_schema_json',
    file: TOOL_TODO,
    start: 177,
    end: 194,
    value: todoSchema,
    source_sha256: readSource(TOOL_TODO).sha,
    content_sha256: sha256hex(Buffer.from(todoSchema, 'utf8')),
  })
  out += '};\n'
  return out
}

function generateToolRender() {
  let out = header('tool result rendering templates and edit failure text')
  for (const group of renderGroups) {
    out += `\npub const ${group.name} = struct {\n`
    for (const entry of typeof group.consts === 'function' ? group.consts() : group.consts) {
      out += structConst('tool_render', group.name, entry.id.slice(group.name.length + 1), extract(entry))
    }
    out += '};\n'
  }
  return out
}

function generateCompaction() {
  let out = header('compaction summary instruction/framing and tool-result pruner defaults', 'B30, B31')
  out += '\n'
  const open = extract(E('compaction.summary_open_tag', SUMMARIZER, 25, 25))
  out += moduleConst('compaction', 'summary_open_tag', open)
  out += moduleConst('compaction', 'summary_close_tag', extract(E('compaction.summary_close_tag', SUMMARIZER, 26, 26)))
  out += moduleConst('compaction', 'instruction', extract(E('compaction.instruction', SUMMARIZER, 36, 69, {
    join: '\n',
    subs: { SUMMARY_OPEN_TAG: open.value },
  })))
  const preamble = extract(E('compaction.checkpoint_preamble', SUMMARIZER, 73, 74))
  out += moduleConst('compaction', 'checkpoint_preamble', preamble)
  out += '/// Replacement user message: replacement_prefix, then the summary, then summary_close_tag.\n'
  out += moduleConst('compaction', 'replacement_prefix', extract(E('compaction.replacement_prefix', SUMMARIZER, 188, 188, {
    pick: 1,
    subs: { CHECKPOINT_PREAMBLE: preamble.value, SUMMARY_OPEN_TAG: open.value },
  })))
  out += moduleConst('compaction', 'prune_marker', extract(E('compaction.prune_marker', PRUNER_CONFIG, 7, 7)))
  out += '\npub const prune_defaults = struct {\n'
  for (const entry of compactionNumberEntries) {
    out += numberConst(entry.id.slice('compaction.prune_'.length), extractNumber(entry))
  }
  out += '};\n'
  return out
}

// The legacy (default) ask_user_question parameter schema compiled by
// packages/core/tools/src/schema.ts. Descriptions are extracted from the tool
// declaration; the shape mirrors the author schema DSL.
function askUserDescription(line, pick = 0) {
  return extract(E('questions.schema_description', TOOL_ASK_USER, line, line, { pick })).value
}

function buildAskUserQuestionSchema() {
  return JSON.stringify({
    type: 'object',
    properties: {
      questions: {
        type: 'array',
        description: askUserDescription(46),
        items: {
          type: 'object',
          additionalProperties: true,
          properties: {
            id: { type: 'string', description: askUserDescription(51, 1) },
            question: { type: 'string', description: askUserDescription(52, 1) },
            header: { type: 'string', description: askUserDescription(55) },
            options: {
              type: 'array',
              description: askUserDescription(59),
              items: {
                type: 'object',
                additionalProperties: true,
                properties: {
                  label: { type: 'string', description: askUserDescription(64, 1) },
                  description: { type: 'string', description: askUserDescription(65, 1) },
                },
                required: ['label'],
              },
            },
            multi_select: { type: 'boolean', description: askUserDescription(71) },
          },
          required: ['id', 'question'],
        },
      },
    },
    required: ['questions'],
  })
}

function generateInteraction() {
  let out = header('approval policy text, ask_user_question tool schema, /plan command/narration text, and exit_plan_mode result/error text', 'B26, B27, B34, B35')
  out += '\npub const approval = struct {\n'
  out += structConst('interaction', 'approval', 'never_sentence',
    extract(E('approval.never_sentence', USER_APPROVAL, 75, 75)))
  out += structConst('interaction', 'approval', 'ask_sentence',
    extract(E('approval.ask_sentence', USER_APPROVAL, 77, 77)))
  out += structConst('interaction', 'approval', 'policy_change_notice',
    extract(E('approval.policy_change_notice', USER_APPROVAL, 219, 219, {
      subs: { 'POLICY_NOTICE_NAMES[previous]': '{s}', 'POLICY_NOTICE_NAMES[policy]': '{s}' },
    })))
  // rc.1 moved the approval denials from core/tools/src/index.ts to pipeline.ts.
  const denials = [
    ['deny_no_service', 529],
    ['deny_no_agent', 535],
    ['deny_rejected', 550],
    ['deny_cancelled', 554],
    ['deny_no_channel', 558],
  ]
  for (const [name, line] of denials) {
    out += structConst('interaction', 'approval', name,
      extract(E(`approval.${name}`, PIPELINE, line, line, {
        pick: 0, subs: { 'exec.name': '{s}' },
      })))
  }
  out += '};\n'
  out += '\npub const ask_user_question = struct {\n'
  out += structConst('interaction', 'ask_user_question', 'name',
    extract(E('questions.name', TOOL_ASK_USER, 40, 40)))
  // rc.1 composes the base sentence with the shared skipped-answer guidance;
  // the composed CONTENT_SHA256 covers both anchors.
  const guidance = extract(E('questions.skipped_answer_guidance', TOOL_ASK_USER_TIMED, 28, 29))
  const descriptionBase = extract(E('questions.description_base', TOOL_ASK_USER, 31, 31))
  out += structConst('interaction', 'ask_user_question', 'description',
    C('questions.description', TOOL_ASK_USER, 31, 32, descriptionBase.value + guidance.value))
  const schema = buildAskUserQuestionSchema()
  out += structConst('interaction', 'ask_user_question', 'input_schema_json', {
    id: 'questions.input_schema_json',
    file: TOOL_ASK_USER,
    start: 42,
    end: 76,
    value: schema,
    source_sha256: readSource(TOOL_ASK_USER).sha,
    content_sha256: sha256hex(Buffer.from(schema, 'utf8')),
  })
  out += '};\n'
  out += '\npub const plan_mode = struct {\n'
  // Settlement lines also carry the command/done kind literal; pick only the
  // text.
  const planTexts = [
    ['command_name', 267],
    ['command_description', 268],
    ['command_hint', 269],
    ['off_attachments_error', 273, 1],
    ['off_committed', 278, 1],
    ['off_queued', 280, 1],
    ['off_cancelled', 282, 1],
    ['off_already_inactive', 289, 1],
    ['on_committed', 305],
    ['on_queued', 306],
    ['narration_on', 522],
    ['narration_off', 523],
    // plan:status section text (alpha.3 `<PLAN_POLICY> + 1`).
    ['status_active', 226],
    ['status_inactive', 227],
    // exit_plan_mode model-visible result and failure text (B35).
    ['exit_approved_result', 329],
    ['exit_dismissed_result', 330],
    ['exit_requires_plan_mode', 340, 0, { EXIT_PLAN_MODE: '{s}' }],
    ['exit_requires_heading', 343, undefined, { EXIT_PLAN_MODE: '{s}' }],
    ['exit_no_channel', 348],
    ['exit_reloaded', 386],
    ['exit_keep_planning', 395],
    ['exit_keep_planning_feedback', 396, 0, { feedback: '{s}' }],
  ]
  // The plan:policy body gains this deployment-owned prefix while the mode has
  // been entered (or a selection is pending); the check runs in plan.zig.
  out += structConst('interaction', 'plan_mode', 'policy_prefix',
    C('plan_mode.policy_prefix', PLAN_MODE, 210, 211,
      'The following instructions apply only while plan mode is active.\n\n'))
  for (const [name, line, pick, subs] of planTexts) {
    const opts = {}
    if (pick !== undefined) opts.pick = pick
    if (subs !== undefined) opts.subs = subs
    out += structConst('interaction', 'plan_mode', name,
      extract(E(`plan_mode.${name}`, PLAN_MODE, line, line, opts)))
  }
  // Deviation: rc.1 folded the no-agent case into the plan-mode check; junclaw
  // keeps the distinct failure (see the deviation table at the top).
  out += structConst('interaction', 'plan_mode', 'exit_requires_agent',
    pinned('plan_mode.exit_requires_agent', PLAN_MODE, 300, 300,
      '{s} requires a calling agent (no session to switch)', RC2_PLAN_MODE_SHA))
  out += '};\n'
  return out
}

function generateRoot() {
  let out = header('generated artifact manifest and content-hash self-check', 'B15, B25b, B26, B27, B30, B31')
  out += 'const std = @import("std");\n\n'
  out += 'pub const system_prompt = @import("system_prompt.zig");\n'
  out += 'pub const tool_schemas = @import("tool_schemas.zig");\n'
  out += 'pub const tool_render = @import("tool_render.zig");\n'
  out += 'pub const compaction = @import("compaction.zig");\n'
  out += 'pub const interaction = @import("interaction.zig");\n\n'
  out += 'pub const Source = struct {\n'
  out += '    id: []const u8,\n'
  out += '    path: []const u8,\n'
  out += '    line_start: u32,\n'
  out += '    line_end: u32,\n'
  out += '    /// SOURCE_SHA256: LF-normalized whole-file hash at generation time.\n'
  out += '    source_sha256: []const u8,\n'
  out += '    /// CONTENT_SHA256: hash of the extracted content.\n'
  out += '    content_sha256: []const u8,\n'
  out += '    content: []const u8,\n'
  out += '};\n\n'
  out += 'pub const sources = [_]Source{\n'
  for (const item of records) {
    out += `    .{ .id = ${zigLiteral(item.id)}, .path = ${zigLiteral(item.path)}, `
    out += `.line_start = ${item.line_start}, .line_end = ${item.line_end}, `
    out += `.source_sha256 = ${zigLiteral(item.source_sha256)}, `
    out += `.content_sha256 = ${zigLiteral(item.content_sha256)}, .content = ${item.expr} },\n`
  }
  out += '};\n\n'
  out += 'pub const SupportingSource = struct {\n'
  out += '    path: []const u8,\n'
  out += '    purpose: []const u8,\n'
  out += '    /// SOURCE_SHA256: LF-normalized whole-file hash at generation time.\n'
  out += '    source_sha256: []const u8,\n'
  out += '};\n\n'
  out += 'pub const supporting_sources = [_]SupportingSource{\n'
  for (const [rel, purpose] of SUPPORTING_SOURCES) {
    const source = readSource(rel)
    out += `    .{ .path = ${zigLiteral(rel)}, .purpose = ${zigLiteral(purpose)}, .source_sha256 = ${zigLiteral(source.sha)} },\n`
  }
  out += '};\n\n'
  out += 'test "generated content hashes match recorded values" {\n'
  out += '    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;\n'
  out += '    for (sources) |source| {\n'
  out += '        std.crypto.hash.sha2.Sha256.hash(source.content, &digest, .{});\n'
  out += '        const hex = std.fmt.bytesToHex(digest, .lower);\n'
  out += '        try std.testing.expectEqualStrings(source.content_sha256, &hex);\n'
  out += '        try std.testing.expectEqual(@as(usize, 64), source.source_sha256.len);\n'
  out += '        try std.testing.expect(source.line_start >= 1);\n'
  out += '        try std.testing.expect(source.line_end >= source.line_start);\n'
  out += '    }\n'
  out += '    for (system_prompt.section_order_sources) |source| {\n'
  out += '        try std.testing.expectEqual(@as(usize, 64), source.source_sha256.len);\n'
  out += '        try std.testing.expect(source.line_start >= 1);\n'
  out += '        try std.testing.expect(source.line_end >= source.line_start);\n'
  out += '    }\n'
  out += '    for (supporting_sources) |source| {\n'
  out += '        try std.testing.expectEqual(@as(usize, 64), source.source_sha256.len);\n'
  out += '        try std.testing.expect(source.path.len > 0);\n'
  out += '    }\n'
  out += '}\n'
  return out
}

function build() {
  const files = {
    'system_prompt.zig': generateSystemPrompt(),
    'tool_schemas.zig': generateToolSchemas(),
    'tool_render.zig': generateToolRender(),
    'compaction.zig': generateCompaction(),
    'interaction.zig': generateInteraction(),
  }
  // root.zig records reference constants from the modules above, so build it last.
  files['root.zig'] = generateRoot()
  return files
}

const args = parseArgs(process.argv.slice(2))
const dshRoot = path.resolve(args['dsh-root'] ?? '/root/jsplug-proto/dsh')
const outDir = path.resolve(args.out ?? 'src/harness/dsh_native/generated')

if (!fs.existsSync(dshRoot)) {
  console.error(`dsh source not found: ${dshRoot}`)
  console.error('Pass --dsh-root, or use the mirror image junclaw:full-dsh-test /opt/dsh/node_modules.')
  process.exit(2)
}

let files
try {
  files = build()
} catch (error) {
  console.error(`generation failed: ${error.message}`)
  process.exit(2)
}

if (args.check) {
  let failed = false
  for (const [name, content] of Object.entries(files)) {
    const target = path.join(outDir, name)
    let actual
    try {
      // A Windows checkout may have converted the committed files to CRLF;
      // compare the semantic LF form, not the working-tree line endings.
      actual = fs.readFileSync(target, 'utf8').replaceAll('\r\n', '\n')
    } catch {
      console.error(`drift: missing ${target}`)
      failed = true
      continue
    }
    if (actual !== content) {
      console.error(`drift: ${target}`)
      failed = true
    } else {
      console.log(`ok: ${target}`)
    }
  }
  process.exit(failed ? 1 : 0)
}

fs.mkdirSync(outDir, { recursive: true })
for (const [name, content] of Object.entries(files)) {
  const target = path.join(outDir, name)
  fs.writeFileSync(target, content, 'utf8')
  console.log(`wrote: ${target}`)
}
