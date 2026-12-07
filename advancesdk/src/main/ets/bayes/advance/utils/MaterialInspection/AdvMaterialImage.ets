import { common2D, drawing } from '@kit.ArkGraphics2D'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { image } from '@kit.ImageKit'
import { BYLog } from '../../../basic/BYLog'

export const MaterialImageMaxSide = 1280
const CompressionSides = [MaterialImageMaxSide, 960, 720, 560]
const JPEGQualities = [88, 78, 68]
const FingerprintLifetime = 24 * 60 * 60 * 1000
const MaxFingerprints = 256

export interface AdvMaterialSignature {
  sha256: Uint8Array
  differenceHash: Uint8Array
  averageLuma: number
  averageColor: number
}

export interface AdvMaterialImageData {
  jpeg: ArrayBuffer
  signature: AdvMaterialSignature
}

export interface AdvMaterialFingerprint {
  adnSourceId: string
  capturedAt: number
  signatures: AdvMaterialSignature[]
}

let recentFingerprints: AdvMaterialFingerprint[] = []

export function imageBounds(size: image.Size): common2D.Rect {
  return { left: 0, top: 0, right: size.width, bottom: size.height }
}

export function fitImageSize(width: number, height: number, maxSide: number): image.Size {
  const scale = Math.min(1, maxSide / Math.max(width, height))
  return { width: Math.max(1, Math.round(width * scale)), height: Math.max(1, Math.round(height * scale)) }
}

export async function releasePixelMap(pixelMap?: image.PixelMap): Promise<void> {
  try {
    await pixelMap?.release()
  } catch (error) {
    BYLog.printE(error)
  }
}

/** 裁剪并缩放到可编辑的 RGBA 画布，供合成和颜色采样使用。 */
export async function renderImageRegion(source: image.PixelMap, region: common2D.Rect,
  size: image.Size): Promise<image.PixelMap> {
  const target = await image.createPixelMap(new ArrayBuffer(size.width * size.height * 4), {
    size,
    srcPixelFormat: image.PixelMapFormat.RGBA_8888,
    pixelFormat: image.PixelMapFormat.RGBA_8888,
    editable: true
  })
  try {
    const canvas = new drawing.Canvas(target)
    canvas.drawColor({ alpha: 255, red: 0, green: 0, blue: 0 })
    canvas.drawImageRectWithSrc(source, region, imageBounds(size),
      new drawing.SamplingOptions(drawing.FilterMode.FILTER_MODE_LINEAR))
    return target
  } catch (error) {
    await releasePixelMap(target)
    throw (error as Error)
  }
}

async function samplePixels(source: image.PixelMap, region: common2D.Rect, size: image.Size): Promise<Uint8Array> {
  const sample = await renderImageRegion(source, region, size)
  try {
    const pixels = new ArrayBuffer(size.width * size.height * 4)
    await sample.readPixels({ pixels, offset: 0, stride: size.width * 4, region: { x: 0, y: 0, size } })
    return new Uint8Array(pixels)
  } finally {
    await releasePixelMap(sample)
  }
}

export async function isMostlyBlack(source: image.PixelMap, region: common2D.Rect): Promise<boolean> {
  if (region.right - region.left < 2 || region.bottom - region.top < 2) {
    return false
  }
  const pixels = await samplePixels(source, region, { width: 24, height: 24 })
  let darkPixels = 0
  for (let index = 0; index < pixels.length; index += 4) {
    if (pixels[index] <= 20 && pixels[index + 1] <= 20 && pixels[index + 2] <= 20) {
      darkPixels++
    }
  }
  return darkPixels >= 24 * 24 * 3 / 4
}

export async function prepareMaterialImage(source: image.PixelMap, maxBytes: number):
  Promise<AdvMaterialImageData | undefined> {
  const size = (await source.getImageInfo()).size
  const bounds = imageBounds(size)
  const packer = image.createImagePacker()
  try {
    let previousSide = 0
    for (const side of CompressionSides) {
      const scaledSize = fitImageSize(size.width, size.height, side)
      const scaledSide = Math.max(scaledSize.width, scaledSize.height)
      if (scaledSide === previousSide) {
        continue
      }
      previousSide = scaledSide

      const scaled = scaledSide < Math.max(size.width, size.height) ?
        await renderImageRegion(source, bounds, scaledSize) : undefined
      try {
        for (const quality of JPEGQualities) {
          // packing 可用于工程最低支持的 API 12。
          const jpeg = await packer.packing(scaled ?? source, { format: 'image/jpeg', quality })
          if (jpeg.byteLength > 0 && jpeg.byteLength <= maxBytes) {
            return { jpeg, signature: await imageSignature(source, bounds, jpeg) }
          }
        }
      } finally {
        await releasePixelMap(scaled)
      }
    }
    return undefined
  } finally {
    try {
      await packer.release()
    } catch (error) {
      BYLog.printE(error)
    }
  }
}

async function imageSignature(source: image.PixelMap, bounds: common2D.Rect, jpeg: ArrayBuffer):
  Promise<AdvMaterialSignature> {
  const md = cryptoFramework.createMd('SHA256')
  await md.update({ data: new Uint8Array(jpeg) })
  const sha256 = (await md.digest()).data
  const pixels = await samplePixels(source, bounds, { width: 9, height: 8 })
  const luma = new Uint8Array(9 * 8)
  let red = 0
  let green = 0
  let blue = 0
  let totalLuma = 0
  for (let index = 0; index < luma.length; index++) {
    const offset = index * 4
    const r = pixels[offset]
    const g = pixels[offset + 1]
    const b = pixels[offset + 2]
    red += r
    green += g
    blue += b
    luma[index] = (r * 77 + g * 150 + b * 29) >> 8
    totalLuma += luma[index]
  }
  const differenceHash = new Uint8Array(8)
  for (let row = 0; row < 8; row++) {
    for (let column = 0; column < 8; column++) {
      const index = row * 9 + column
      differenceHash[row] = (differenceHash[row] << 1) | (luma[index] > luma[index + 1] ? 1 : 0)
    }
  }
  const averageColor = (Math.floor(red / luma.length) << 16) |
    (Math.floor(green / luma.length) << 8) | Math.floor(blue / luma.length)
  return { sha256, differenceHash, averageLuma: Math.floor(totalLuma / luma.length), averageColor }
}

function sameSignature(first: AdvMaterialSignature, second: AdvMaterialSignature): boolean {
  if (first.sha256.every((byte: number, index: number) => byte === second.sha256[index])) {
    return true
  }
  if (Math.abs(first.averageLuma - second.averageLuma) > 12) {
    return false
  }
  for (let shift = 0; shift <= 16; shift += 8) {
    if (Math.abs(((first.averageColor >> shift) & 255) - ((second.averageColor >> shift) & 255)) > 16) {
      return false
    }
  }
  let changedBits = 0
  for (let index = 0; index < first.differenceHash.length; index++) {
    let bits = first.differenceHash[index] ^ second.differenceHash[index]
    while (bits) {
      bits &= bits - 1
      if (++changedBits > 3) {
        return false
      }
    }
  }
  return true
}

/** 同一广告源命中已有指纹时返回 undefined，否则占用本次上传的去重记录。 */
export function registerMaterialFingerprint(adnSourceId: string, signatures: AdvMaterialSignature[],
  capturedAt: number): AdvMaterialFingerprint | undefined {
  recentFingerprints = recentFingerprints.filter((item) => capturedAt - item.capturedAt <= FingerprintLifetime)
  const representatives: AdvMaterialSignature[] = []
  for (const signature of signatures) {
    if (!representatives.some((previous) => sameSignature(signature, previous))) {
      representatives.push(signature)
    }
  }
  for (const fingerprint of recentFingerprints) {
    const previous = fingerprint.signatures
    if (fingerprint.adnSourceId !== adnSourceId || (previous.length === 1) !== (representatives.length === 1)) {
      continue
    }
    // 动态画面至少匹配两幅不同图片，静态画面匹配一张即可。
    const requiredMatches = Math.min(2, representatives.length, previous.length)
    const matched = new Set<number>()
    for (const signature of representatives) {
      const index = previous.findIndex((candidate, index) => !matched.has(index) && sameSignature(signature, candidate))
      if (index >= 0) {
        matched.add(index)
      }
    }
    if (requiredMatches > 0 && matched.size >= requiredMatches) {
      return undefined
    }
  }
  const fingerprint: AdvMaterialFingerprint = { adnSourceId, capturedAt, signatures: representatives }
  recentFingerprints.push(fingerprint)
  if (recentFingerprints.length > MaxFingerprints) {
    recentFingerprints.shift()
  }
  return fingerprint
}

/** 上传失败时释放去重记录，后续曝光可以再次尝试。 */
export function removeMaterialFingerprint(fingerprint: AdvMaterialFingerprint): void {
  const index = recentFingerprints.indexOf(fingerprint)
  if (index >= 0) {
    recentFingerprints.splice(index, 1)
  }
}
