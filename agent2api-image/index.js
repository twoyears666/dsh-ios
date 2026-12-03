/**
 * Agent2Api image tools for DSH: model discovery plus image generation and
 * reference-image editing through a local Agent2Api gateway.
 *
 * The gateway contract follows the Agent2Api API docs:
 * - `POST /v1/images/generations` (JSON) and `POST /v1/images/edits`
 *   (JSON with `images[].image_url`, or multipart) share one parameter set.
 * - Responses are `{ created, data: [{ b64_json | url, revised_prompt? }],
 *   output_format? }`; there is no image event stream.
 * - `GET /v1/images/files/{id}` serves a temporary download link.
 * - `GET /v1/models` reports `kind`, `supports_image_generation` and
 *   `supports_image_editing`, and the docs tell clients to trust it over
 *   upstream default model names.
 *
 * Requests are never retried: the docs warn that a timeout or an uncertain
 * result may already have consumed account quota.
 *
 * This module deliberately imports nothing from `@deepseek-ai/*`: a bundle
 * installed from a workspace directory resolves its imports from that
 * directory, where the harness packages are absent, so tool definitions are
 * declared as plain objects and arguments are validated here.
 * @module @local/dsh-agent2api-image
 */

import { readFileSync } from 'node:fs'
import { mkdir as mkdirAsync, writeFile as writeFileAsync } from 'node:fs/promises'
import { isAbsolute, join } from 'node:path'

/** Gateway defaults documented by Agent2Api. */
const DEFAULT_BASE_URL = 'http://127.0.0.1:3065'
const DEFAULT_TIMEOUT_MS = 300_000

/** Documented per-image upload ceiling for reference images. */
const MAX_REFERENCE_IMAGE_BYTES = 10 * 1024 * 1024
/** Documented inline-JSON ceiling for an edit request after base64 expansion. */
const MAX_EDIT_JSON_BYTES = 14 * 1024 * 1024
/** Upper bound this tool accepts for `n`, keeping one call's output reviewable. */
const MAX_IMAGES_PER_CALL = 4

const QUALITY_VALUES = ['auto', 'standard', 'hd', 'low', 'medium', 'high', 'xhigh', 'max']
const BACKGROUND_VALUES = ['auto', 'opaque', 'transparent']
const OUTPUT_FORMATS = ['png', 'jpeg', 'webp']

const MEDIA_TYPES = {
  png: 'image/png',
  jpeg: 'image/jpeg',
  webp: 'image/webp',
}

/** Where the gateway key and overrides are read from when no row config supplies them. */
const SETTINGS_FILE_NAME = 'agent2api-image.json'

/** Image metadata carried in a tool result and rendered as an image block. */
const IMAGE_VALUE_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  required: ['attachmentId', 'mediaType', 'bytes', 'width', 'height', 'path'],
  properties: {
    attachmentId: { type: 'string' },
    mediaType: { type: 'string', enum: ['image/png', 'image/jpeg', 'image/webp', 'image/gif'] },
    bytes: { type: 'integer' },
    width: { type: 'integer' },
    height: { type: 'integer' },
    name: { type: 'string' },
    path: { type: 'string' },
  },
}

/** Failure raised by a gateway call, carrying the HTTP status when one exists. */
class GatewayError extends Error {
  /**
   * @param message - actionable, model-facing text.
   * @param code - short machine code for the failure kind.
   * @param status - HTTP status, or undefined for transport failures.
   */
  constructor(message, code, status) {
    super(message)
    this.name = 'GatewayError'
    this.code = code
    this.status = status
  }
}

/** Invalid model-supplied arguments, matching the harness's `INVALID_ARGS` convention. */
class ToolInputError extends Error {
  /** @param violations - one message per rejected argument. */
  constructor(violations) {
    super(`invalid arguments: ${violations.join('; ')}`)
    this.name = 'ToolArgsError'
    this.code = 'INVALID_ARGS'
    this.violations = violations
  }
}

/** Read an environment variable without assuming `process.env` is present. */
function envValue(name) {
  const value = typeof process === 'undefined' ? undefined : process.env?.[name]
  return typeof value === 'string' && value.trim() !== '' ? value.trim() : undefined
}

/** The settings file path this plugin documents, or undefined without a home directory. */
function settingsFilePath() {
  const base = envValue('XDG_CONFIG_HOME')
    ?? (envValue('HOME') === undefined ? undefined : join(envValue('HOME'), '.config'))
  return base === undefined ? undefined : join(base, SETTINGS_FILE_NAME)
}

/** Read the settings file, tolerating an absent or malformed file. */
function readSettings() {
  const path = settingsFilePath()
  if (path === undefined) return {}
  try {
    const parsed = JSON.parse(readFileSync(path, 'utf8'))
    return parsed !== null && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {}
  } catch {
    return {}
  }
}

/** Trim trailing slashes so path joins never double up. */
function normalizeBaseUrl(value) {
  return value.replace(/\/+$/u, '')
}

/**
 * Resolve the gateway key for this operation, in priority order:
 * 1. `ctx.credentials` ref `WORKBUDDY_API_KEY` — the same stored key DSH's
 *    current `workbuddy` provider uses to reach 127.0.0.1:3065 (its value is
 *    an `sk-a2a-*` Agent2Api gateway key). This is the default path.
 * 2. Explicit plugin row config / settings file / AGENT2API_* env vars —
 *    an override for deployments that use a different key.
 * @returns the effective gateway settings.
 */
async function resolveSettings(ctx, config) {
  const row = config !== null && typeof config === 'object' ? config : {}
  const merged = { ...readSettings(), ...row }

  // DSH's current provider key is the default credential. Resolve per call so
  // a rotated key reaches the next operation without a restart.
  let currentKey
  if (ctx !== undefined && typeof ctx.get === 'function') {
    const credentials = ctx.get('credentials')
    if (credentials !== undefined && typeof credentials.resolve === 'function') {
      try {
        const hit = await credentials.resolve('WORKBUDDY_API_KEY')
        if (hit !== undefined && typeof hit.value === 'string' && hit.value.trim() !== '') {
          currentKey = hit.value.trim()
        }
      } catch {
        // A missing or unavailable credential store simply falls through.
      }
    }
  }

  const baseUrl = typeof merged.baseUrl === 'string' && merged.baseUrl.trim() !== ''
    ? normalizeBaseUrl(merged.baseUrl.trim())
    : DEFAULT_BASE_URL
  const explicitKey = typeof merged.apiKey === 'string' && merged.apiKey.trim() !== ''
    ? merged.apiKey.trim()
    : envValue('AGENT2API_KEY') ?? envValue('AGENT2API_GATEWAY_KEY') ?? envValue('GATEWAY_KEY')
  const apiKey = explicitKey ?? currentKey
  const timeoutMs = typeof merged.timeoutMs === 'number' && Number.isFinite(merged.timeoutMs) && merged.timeoutMs > 0
    ? merged.timeoutMs
    : DEFAULT_TIMEOUT_MS
  const model = typeof merged.model === 'string' && merged.model.trim() !== '' ? merged.model.trim() : undefined
  return { baseUrl, apiKey, timeoutMs, model }
}

/** The actionable remedy shared by every authentication failure. */
function authRemedy() {
  const path = settingsFilePath()
  const where = path === undefined ? 'the plugin settings file' : path
  return `Ensure DSH's current provider key (WORKBUDDY_API_KEY in its credential store) is set and enabled on the Agent2Api "Gateway key" page, `
    + `or override it with {"apiKey": "..."} in ${where} / AGENT2API_KEY.`
}

/**
 * Request one JSON document from the gateway, mapping transport and HTTP
 * failures onto actionable messages. Never retries.
 * @param url - absolute request URL.
 * @param init - fetch options; the caller supplies headers and body.
 * @param timeoutMs - client-side deadline for the whole exchange.
 * @param signal - caller cancellation from the tool execution.
 * @param what - human-readable operation name used in messages.
 * @returns the parsed JSON body.
 */
async function requestJson(url, init, timeoutMs, signal, what) {
  const timeout = AbortSignal.timeout(timeoutMs)
  const composed = signal === undefined ? timeout : AbortSignal.any([signal, timeout])
  let response
  try {
    response = await fetch(url, { ...init, signal: composed })
  } catch (error) {
    if (signal?.aborted === true) throw error
    if (error?.name === 'TimeoutError' || timeout.aborted) {
      throw new GatewayError(
        `${what} timed out after ${Math.round(timeoutMs / 1000)}s. The gateway may still have generated (and charged for) the image, `
          + 'so do not resubmit blindly; check the Agent2Api request log before trying again.',
        'GATEWAY_TIMEOUT',
        undefined,
      )
    }
    throw new GatewayError(
      `cannot reach the Agent2Api gateway at ${new URL(url).origin}: ${error?.message ?? String(error)}. `
        + 'Confirm Agent2Api is running and that the gateway address in this plugin\'s settings points at it.',
      'GATEWAY_UNREACHABLE',
      undefined,
    )
  }

  const text = await response.text()
  let payload
  try {
    payload = text === '' ? undefined : JSON.parse(text)
  } catch {
    payload = undefined
  }

  if (!response.ok) throw httpFailure(response.status, payload, text, what)
  if (payload === undefined) {
    throw new GatewayError(`${what} returned an empty or non-JSON response (HTTP ${response.status}).`, 'GATEWAY_BAD_RESPONSE', response.status)
  }
  return payload
}

/**
 * Translate one non-2xx gateway response into an actionable failure, preferring
 * the gateway's own `error.message`.
 * @param status - HTTP status code.
 * @param payload - parsed body, when it was JSON.
 * @param text - raw body, used when parsing failed.
 * @param what - operation name used in messages.
 * @returns the failure to throw.
 */
function httpFailure(status, payload, text, what) {
  const detail = typeof payload?.error?.message === 'string' && payload.error.message !== ''
    ? payload.error.message
    : text.slice(0, 400).trim()
  const suffix = detail === '' ? '' : ` Gateway said: ${detail}`

  if (status === 401 || status === 403) {
    return new GatewayError(`${what} was rejected (HTTP ${status}): the gateway key is missing, disabled, or not allowed to use this model. ${authRemedy()}${suffix}`, 'GATEWAY_AUTH', status)
  }
  if (status === 404) {
    return new GatewayError(`${what} failed (HTTP 404): the endpoint or model was not found on this gateway. Check the gateway address and the model id from the image_models tool.${suffix}`, 'GATEWAY_NOT_FOUND', status)
  }
  if (status === 429) {
    return new GatewayError(`${what} was rate limited (HTTP 429). Wait for the account to cool down instead of retrying immediately.${suffix}`, 'GATEWAY_RATE_LIMITED', status)
  }
  if (status === 503) {
    return new GatewayError(`${what} is unavailable (HTTP 503): this key currently has no image model for the requested operation. `
      + `Call the image_models tool to list models with supportsGeneration/supportsEditing, then pass an explicit \`model\`.${suffix}`, 'GATEWAY_NO_MODEL', status)
  }
  if (status >= 500) {
    return new GatewayError(`${what} failed upstream (HTTP ${status}). The request may or may not have been charged; check the Agent2Api request log before retrying.${suffix}`, 'GATEWAY_UPSTREAM', status)
  }
  return new GatewayError(`${what} was rejected (HTTP ${status}).${suffix}`, 'GATEWAY_REJECTED', status)
}

/** Identify an image by its file signature; the gateway only promises PNG/JPEG/WebP. */
function sniffMediaType(bytes) {
  const startsWith = (offset, expected) => expected.every((byte, index) => bytes[offset + index] === byte)
  if (startsWith(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return 'image/png'
  if (startsWith(0, [0xff, 0xd8, 0xff])) return 'image/jpeg'
  const ascii = (offset, value) => value.split('').every((char, index) => bytes[offset + index] === char.charCodeAt(0))
  if (ascii(0, 'RIFF') && ascii(8, 'WEBP')) return 'image/webp'
  if (ascii(0, 'GIF87a') || ascii(0, 'GIF89a')) return 'image/gif'
  return undefined
}

/** File extension for a media type, used only for the saved file's name. */
function extensionFor(mediaType) {
  switch (mediaType) {
    case 'image/png': return 'png'
    case 'image/jpeg': return 'jpg'
    case 'image/webp': return 'webp'
    case 'image/gif': return 'gif'
    default: return 'bin'
  }
}

/** Resolve the directory a call writes into: the argument, else the session working directory. */
async function resolveOutputDirectory(ctx, exec, requested) {
  const workingDirectory = ctx.get('workingDirectory')
  const cwd = exec.agent !== undefined && workingDirectory !== undefined
    ? await workingDirectory.ensure(exec.agent, exec.signal)
    : undefined
  const baseTarget = await ctx.fs.resolve(cwd ?? process.cwd(), { signal: exec.signal })
  const basePath = ctx.fs.processPath(baseTarget)
  if (typeof requested !== 'string' || requested.trim() === '') return { displayPath: basePath }
  const absolute = isAbsolute(requested.trim()) ? requested.trim() : join(basePath, requested.trim())
  await mkdirAsync(absolute, { recursive: true })
  return { displayPath: ctx.fs.processPath(await ctx.fs.resolve(absolute, { signal: exec.signal })) }
}

/** A timestamped, collision-free file stem for one generated image. */
function fileStem(index) {
  const stamp = new Date().toISOString().replace(/[:.]/gu, '-').slice(0, 19)
  return `agent2api-${stamp}-${index + 1}`
}

/**
 * Save one image's bytes beside the session and publish it to the attachment store.
 * A file is always written; the attachment is best-effort so an image the
 * deployment refuses to display still lands on disk with an explanation.
 * @returns the saved path, an optional attachment record, and an optional note.
 */
async function persistImage(ctx, exec, bytes, options) {
  const { directory, index, declaredMediaType } = options
  const mediaType = sniffMediaType(bytes) ?? declaredMediaType ?? 'image/png'
  const fileName = `${fileStem(index)}.${extensionFor(mediaType)}`
  const target = await ctx.fs.resolve(join(directory.displayPath, fileName), { signal: exec.signal })
  const absolute = ctx.fs.processPath(target)
  await writeFileAsync(absolute, bytes)

  const attachments = ctx.get('attachments')
  if (attachments === undefined) {
    return { path: absolute, note: 'no attachment service is mounted, so this image cannot be shown inline; open the saved file instead' }
  }
  try {
    const ref = await attachments.saveImage({ data: bytes, mediaType, name: fileName })
    return {
      path: absolute,
      image: {
        attachmentId: ref.attachmentId,
        mediaType: ref.mediaType,
        bytes: ref.bytes,
        width: ref.width,
        height: ref.height,
        name: ref.name ?? fileName,
        path: absolute,
      },
    }
  } catch (error) {
    const limit = attachments.imageLimits
    return {
      path: absolute,
      note: `saved to disk but not shown inline (${error?.message ?? String(error)}); `
        + `this deployment displays images up to ${limit.maxImageDimension}px per side and ${limit.maxImageBytes} bytes`,
    }
  }
}

/**
 * Turn one `images[]` reference into the inline `image_url` value the gateway accepts:
 * an HTTP(S) URL, a `data:` URL, or a previously returned `/v1/images/files/{id}` link.
 */
async function resolveReferenceImage(ctx, exec, reference, index) {
  const trimmed = reference.trim()
  if (trimmed === '') throw new ToolInputError([`images[${index}] must be a non-empty string`])
  if (/^(?:https?|data):/iu.test(trimmed)) return trimmed

  let target
  try {
    target = await ctx.fs.resolve(trimmed, { signal: exec.signal })
  } catch (error) {
    throw new GatewayError(
      `images[${index}] "${trimmed}" is neither an http(s)/data URL nor a readable local file (${error?.message ?? String(error)}). `
        + 'Pass a full URL, a data URL, a gateway /v1/images/files/{id} link, or a local image path.',
      'REFERENCE_UNREADABLE',
      undefined,
    )
  }
  const info = await ctx.fs.stat(target, exec.signal)
  if (info === undefined || info.type !== 'file') {
    throw new GatewayError(
      `images[${index}] "${trimmed}" is not a readable local file, and it is not an http(s)/data URL.`,
      'REFERENCE_NOT_FOUND',
      undefined,
    )
  }
  const bytes = await ctx.fs.readBytes(target, exec.signal, MAX_REFERENCE_IMAGE_BYTES)
  if (bytes.byteLength > MAX_REFERENCE_IMAGE_BYTES) {
    throw new GatewayError(
      `images[${index}] "${trimmed}" exceeds the ${MAX_REFERENCE_IMAGE_BYTES / (1024 * 1024)} MiB per-image upload limit; downscale it first.`,
      'REFERENCE_TOO_LARGE',
      undefined,
    )
  }
  const mediaType = sniffMediaType(bytes)
  if (mediaType === undefined || mediaType === 'image/gif') {
    throw new GatewayError(
      `images[${index}] "${trimmed}" is not a PNG, JPEG or WebP image; the gateway rejects other formats for reference images.`,
      'REFERENCE_UNSUPPORTED_FORMAT',
      undefined,
    )
  }
  return `data:${mediaType};base64,${Buffer.from(bytes).toString('base64')}`
}

/** Compose the shared image parameter set, omitting everything the model left out. */
function buildImageBody(args, defaultModel) {
  const body = { prompt: args.prompt }
  const model = typeof args.model === 'string' && args.model.trim() !== '' ? args.model.trim() : defaultModel
  if (model !== undefined) body.model = model
  if (args.n !== undefined) body.n = args.n
  if (typeof args.size === 'string' && args.size.trim() !== '') body.size = args.size.trim()
  if (args.quality !== undefined) body.quality = args.quality
  if (args.background !== undefined) body.background = args.background
  if (args.output_format !== undefined) body.output_format = args.output_format
  // Always ask for bytes: the tool must save every result to disk, and a URL
  // would add a second, expiring download hop for no benefit.
  body.response_format = 'b64_json'
  return body
}

/**
 * Validate the model-supplied image parameters the gateway would otherwise
 * reject with an opaque message.
 */
function validateImageArgs(args) {
  const violations = []
  if (typeof args.prompt !== 'string' || args.prompt.trim() === '') violations.push('prompt must be a non-empty string')
  else if (args.prompt.length > 32_000) violations.push('prompt must be at most 32000 characters')
  if (args.n !== undefined && (!Number.isInteger(args.n) || args.n < 1 || args.n > MAX_IMAGES_PER_CALL)) {
    violations.push(`n must be an integer between 1 and ${MAX_IMAGES_PER_CALL}`)
  }
  if (args.images !== undefined) {
    if (!Array.isArray(args.images)) violations.push('images must be an array of strings')
    else if (args.images.length < 1 || args.images.length > 16) violations.push('images must contain between 1 and 16 references')
  }
  if (typeof args.size === 'string' && args.size.trim() !== '' && args.size.trim() !== 'auto') {
    const match = /^(\d{1,4})x(\d{1,4})$/u.exec(args.size.trim())
    if (match === null) violations.push('size must be "auto" or WIDTHxHEIGHT, such as 1024x1024')
    else if (Number(match[1]) < 1 || Number(match[1]) > 8192 || Number(match[2]) < 1 || Number(match[2]) > 8192) {
      violations.push('size edges must be between 1 and 8192 pixels')
    }
  }
  if (violations.length > 0) throw new ToolInputError(violations)
}

/** Register the Agent2Api image tools. */
export function apply(ctx, config) {
  /** Resolve settings per call so a rotated credential needs no restart. */
  const settings = () => resolveSettings(ctx, config)

  /** Fail before any I/O when no gateway key can be resolved. */
  const requireKey = async () => {
    const current = await settings()
    if (current.apiKey === undefined) {
      throw new GatewayError(`the Agent2Api gateway key is not configured. ${authRemedy()}`, 'GATEWAY_NO_KEY', undefined)
    }
    return current
  }

  ctx.tools.register({
    name: 'image_models',
    description: 'List the image models an Agent2Api gateway currently offers for this key, with whether each one can generate images '
      + 'and accept reference images for editing. Call this before generating when you are unsure which model id to pass.',
    parameters: { type: 'object', properties: {}, additionalProperties: false },
    output: {
      schema: {
        type: 'object',
        additionalProperties: false,
        required: ['models'],
        properties: {
          models: {
            type: 'array',
            items: {
              type: 'object',
              additionalProperties: false,
              required: ['id', 'supportsGeneration', 'supportsEditing'],
              properties: {
                id: { type: 'string' },
                name: { type: 'string' },
                provider: { type: 'string' },
                supportsGeneration: { type: 'boolean' },
                supportsEditing: { type: 'boolean' },
              },
            },
          },
        },
      },
      render: (_args, value) => [{ type: 'text', text: formatModelList(value.models) }],
      presentationMeta: () => ({}),
    },
    isConcurrencySafe: () => true,
    timeoutMs: 60_000,
    async execute(_args, exec) {
      const current = await requireKey()
      const payload = await requestJson(
        `${current.baseUrl}/v1/models`,
        { method: 'GET', headers: { Authorization: `Bearer ${current.apiKey}`, Accept: 'application/json' } },
        current.timeoutMs,
        exec.signal,
        'Listing image models',
      )
      const entries = Array.isArray(payload?.data) ? payload.data : []
      const models = entries
        .filter(entry => entry?.kind === 'image' || entry?.supports_image_generation === true || entry?.supports_image_editing === true)
        .map(entry => ({
          id: String(entry.id),
          ...typeof entry.name === 'string' && entry.name !== '' ? { name: entry.name } : {},
          ...typeof entry.owned_by === 'string' && entry.owned_by !== '' ? { provider: entry.owned_by } : {},
          supportsGeneration: entry.supports_image_generation === true,
          supportsEditing: entry.supports_image_editing === true,
        }))
      return { models }
    },
    presentCall: () => ({ card: 'generic', title: 'List Agent2Api image models', kind: 'search' }),
  })

  ctx.tools.register({
    name: 'image_generate',
    description: 'Generate an image from a text prompt through a local Agent2Api gateway, or edit existing images when `images` is given. '
      + 'Saves each returned image as a file in the session directory and returns it for viewing when the deployment permits images. '
      + 'This is reference-image editing, not masked inpainting: there is no mask, so describe what to keep and what to change in the prompt. '
      + 'Generation can consume account quota; a timed-out or unclear result must not be resubmitted blindly.',
    parameters: {
      type: 'object',
      additionalProperties: false,
      required: ['prompt'],
      properties: {
        prompt: {
          type: 'string',
          description: 'What to draw, or — when editing — what to keep and what to change. Up to 32000 characters; '
            + 'there is no mask, so name the region and the goal explicitly.',
        },
        images: {
          type: 'array',
          items: { type: 'string' },
          description: 'Reference images for editing, 1–16 entries. Each is an http(s) URL, a data URL, a gateway '
            + '/v1/images/files/{id} link, or a local PNG/JPEG/WebP path (max 10 MiB each). Omit to generate from the prompt alone. '
            + 'Order matters: say which reference is the subject and which is the style.',
        },
        model: {
          type: 'string',
          description: 'Image model id from the image_models tool. Omit to let the gateway pick a model that supports the operation.',
        },
        n: {
          type: 'integer',
          description: `How many images to produce, 1–${MAX_IMAGES_PER_CALL}. Defaults to 1. Some providers only allow 1.`,
        },
        size: {
          type: 'string',
          description: 'Omit for the model default, or pass "auto" or WIDTHxHEIGHT such as 1024x1024 (edges 1–8192). '
            + 'Providers may restrict aspect ratios and resolution, so exact pixels are not guaranteed.',
        },
        quality: {
          type: 'string',
          enum: QUALITY_VALUES,
          description: 'Quality hint. Not every provider accepts every value; some accept only auto/standard.',
        },
        background: {
          type: 'string',
          enum: BACKGROUND_VALUES,
          description: 'Background handling. Transparency depends on the model and is not produced by post-processing.',
        },
        output_format: {
          type: 'string',
          enum: OUTPUT_FORMATS,
          description: 'Requested encoding for the gateway output. Defaults to png. JPEG cannot keep transparency; '
            + 'the saved file uses the actual bytes returned by the gateway.',
        },
        output_dir: {
          type: 'string',
          description: 'Directory to save into, relative to the session directory. Defaults to the session directory itself.',
        },
      },
    },
    output: {
      schema: {
        type: 'object',
        additionalProperties: false,
        required: ['paths', 'images'],
        properties: {
          paths: { type: 'array', items: { type: 'string' } },
          images: { type: 'array', items: IMAGE_VALUE_SCHEMA },
          model: { type: 'string' },
          outputFormat: { type: 'string' },
          revisedPrompts: { type: 'array', items: { type: 'string' } },
          notes: { type: 'array', items: { type: 'string' } },
        },
      },
      render: (_args, value) => {
        const blocks = [{ type: 'text', text: formatGenerationOutput(value) }]
        for (const image of value.images) {
          blocks.push({
            type: 'image',
            attachment: {
              attachmentId: image.attachmentId,
              mediaType: image.mediaType,
              bytes: image.bytes,
              width: image.width,
              height: image.height,
              ...image.name === undefined ? {} : { name: image.name },
            },
          })
        }
        return blocks
      },
      presentationMeta: (_args, value) => ({ paths: value.paths }),
    },
    // One call spends account quota and writes fresh files, so never overlap it.
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      validateImageArgs(args)
      const current = await requireKey()

      const directory = await resolveOutputDirectory(ctx, exec, args.output_dir)
      const editing = Array.isArray(args.images) && args.images.length > 0
      const body = buildImageBody(args, current.model)
      if (editing) {
        const references = []
        for (const [index, reference] of args.images.entries()) {
          references.push({ image_url: await resolveReferenceImage(ctx, exec, reference, index) })
        }
        body.images = references
        const payloadBytes = Buffer.byteLength(JSON.stringify(body), 'utf8')
        if (payloadBytes > MAX_EDIT_JSON_BYTES) {
          throw new GatewayError(
            `the inline edit request is ${(payloadBytes / (1024 * 1024)).toFixed(1)} MiB, above the gateway's 14 MiB JSON limit; `
              + 'send fewer or smaller reference images.',
            'REFERENCE_PAYLOAD_TOO_LARGE',
            undefined,
          )
        }
      }

      const payload = await requestJson(
        `${current.baseUrl}/v1/images/${editing ? 'edits' : 'generations'}`,
        {
          method: 'POST',
          headers: { Authorization: `Bearer ${current.apiKey}`, 'Content-Type': 'application/json', Accept: 'application/json' },
          body: JSON.stringify(body),
        },
        current.timeoutMs,
        exec.signal,
        editing ? 'Editing the image' : 'Generating the image',
      )

      const entries = Array.isArray(payload?.data) ? payload.data : []
      if (entries.length === 0) {
        throw new GatewayError(
          `${editing ? 'The edit' : 'The generation'} returned no images. The gateway reported success but produced no data entries; `
            + 'do not resubmit blindly — check the Agent2Api request log first.',
          'GATEWAY_EMPTY_RESULT',
          undefined,
        )
      }

      const declared = typeof payload.output_format === 'string' ? payload.output_format : args.output_format
      const declaredMediaType = MEDIA_TYPES[declared]
      const notes = []
      const images = []
      const paths = []
      const revisedPrompts = []

      for (const [index, entry] of entries.entries()) {
        const bytes = await imageBytes(entry, current.apiKey, current.timeoutMs, exec.signal, index)
        if (bytes === undefined) {
          notes.push(`image ${index + 1} was reported by the gateway but carried neither b64_json nor a usable url; it was skipped`)
          continue
        }
        const saved = await persistImage(ctx, exec, bytes, { directory, index, declaredMediaType })
        paths.push(saved.path)
        if (saved.note !== undefined) notes.push(`image ${index + 1}: ${saved.note}`)
        if (saved.image !== undefined) images.push(saved.image)
        if (typeof entry.revised_prompt === 'string' && entry.revised_prompt !== '') revisedPrompts.push(entry.revised_prompt)
      }

      if (paths.length === 0) {
        throw new GatewayError(
          `${editing ? 'The edit' : 'The generation'} returned entries but none could be decoded into image bytes.`,
          'GATEWAY_UNDECODABLE_RESULT',
          undefined,
        )
      }

      const limit = ctx.get('attachments')?.imageLimits.maxImagesPerMessage
      if (limit !== undefined && images.length > limit) {
        const dropped = images.splice(limit)
        notes.push(`${dropped.length} extra image(s) were saved to disk but not attached, because this deployment displays at most ${limit} per result`)
      }

      return {
        paths,
        images,
        ...typeof body.model === 'string' ? { model: body.model } : {},
        ...declared !== undefined ? { outputFormat: declared } : {},
        ...revisedPrompts.length > 0 ? { revisedPrompts } : {},
        ...notes.length > 0 ? { notes } : {},
      }
    },
    presentCall(args) {
      const editing = Array.isArray(args.images) && args.images.length > 0
      return {
        card: 'generic',
        title: `${editing ? 'Edit image' : 'Generate image'}: ${truncate(args.prompt, 72)}`,
        kind: 'other',
      }
    },
  })
}

/** Fetch or decode one result entry into bytes. */
async function imageBytes(entry, apiKey, timeoutMs, signal, index) {
  if (typeof entry?.b64_json === 'string' && entry.b64_json !== '') {
    return new Uint8Array(Buffer.from(entry.b64_json, 'base64'))
  }
  if (typeof entry?.url !== 'string' || entry.url === '') return undefined

  // Gateway temporary links carry their own token and need no Authorization;
  // upstream signed links reject an extra header on some providers.
  const timeout = AbortSignal.timeout(timeoutMs)
  const composed = signal === undefined ? timeout : AbortSignal.any([signal, timeout])
  const response = await fetch(entry.url, { signal: composed })
  if (!response.ok) {
    if (response.status === 401 || response.status === 403) {
      const retried = await fetch(entry.url, { signal: composed, headers: { Authorization: `Bearer ${apiKey}` } })
      if (retried.ok) return new Uint8Array(await retried.arrayBuffer())
    }
    throw new GatewayError(
      `downloading image ${index + 1} failed (HTTP ${response.status}). This result arrived as a URL even though the tool requested `
        + 'b64_json, so the gateway or upstream ignored that preference. Gateway temporary links expire one hour after generation; '
        + 'check the Agent2Api request log before generating again, since a new request consumes quota.',
      'IMAGE_DOWNLOAD_FAILED',
      response.status,
    )
  }
  return new Uint8Array(await response.arrayBuffer())
}

/** Shorten one line of prompt text for a card title. */
function truncate(text, limit) {
  const single = String(text ?? '').replace(/\s+/gu, ' ').trim()
  return single.length <= limit ? single : `${single.slice(0, limit - 1)}…`
}

/** Model-facing text for a successful generation. */
function formatGenerationOutput(value) {
  const lines = []
  lines.push(`<saved>${value.paths.join('\n')}</saved>`)
  lines.push('<type>image</type>')
  lines.push('<content>')
  const details = value.images.map(image => `${image.name ?? 'image'} (${image.mediaType}, ${image.width}x${image.height} px, ${image.bytes} bytes)`)
  lines.push(details.length > 0 ? details.join('\n') : `${value.paths.length} image(s) saved to disk`)
  lines.push('</content>')
  if (value.model !== undefined) lines.push(`model: ${value.model}`)
  if (value.outputFormat !== undefined) lines.push(`output_format: ${value.outputFormat}`)
  if (value.revisedPrompts !== undefined && value.revisedPrompts.length > 0) {
    lines.push(`revised prompt: ${value.revisedPrompts.join(' | ')}`)
  }
  for (const note of value.notes ?? []) lines.push(`note: ${note}`)
  return lines.join('\n')
}

/** Model-facing text for the model listing. */
function formatModelList(models) {
  if (models.length === 0) {
    return 'No image models are available to this gateway key. Add an image-capable provider account in Agent2Api, '
      + 'or check that the key is allowed to use one.'
  }
  const rows = models.map((model) => {
    const capabilities = [model.supportsGeneration ? 'generate' : undefined, model.supportsEditing ? 'edit' : undefined]
      .filter(part => part !== undefined)
      .join(' + ')
    const provider = model.provider === undefined ? '' : ` — ${model.provider}`
    return `${model.id} (${capabilities === '' ? 'no image capability advertised' : capabilities})${provider}`
  })
  return `${models.length} image model(s) available:\n${rows.join('\n')}`
}

/** Plugin display name used by the loader. */
export const name = 'agent2api-image'

/** Host services this plugin needs before it can register its tools. */
export const inject = ['tools', 'fs', 'attachments', 'credentials']
