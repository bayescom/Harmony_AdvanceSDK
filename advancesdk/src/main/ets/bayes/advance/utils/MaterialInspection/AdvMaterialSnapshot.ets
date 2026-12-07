import { common2D, drawing } from '@kit.ArkGraphics2D'
import { FrameNode, UIContext, window } from '@kit.ArkUI'
import { fileIo } from '@kit.CoreFileKit'
import { image } from '@kit.ImageKit'
import { media } from '@kit.MediaKit'
import { BYLog } from '../../../basic/BYLog'
import { fitImageSize, imageBounds, isMostlyBlack, MaterialImageMaxSide, releasePixelMap,
  renderImageRegion } from './AdvMaterialImage'

/** 截帧时可获取的播放器信息。视频区域未填写组件 ID 时使用采样目标区域。 */
export interface AdvMaterialVideoSource {
  readonly componentId?: string
  /** 播放 Surface 的 ID 和缓冲区像素尺寸，用于读取正在显示的帧。 */
  readonly surfaceId?: string
  readonly surfaceSize?: image.Size
  /** 可读的本地视频路径和当前播放位置（ms），用于 Surface 无可用画面时补帧。 */
  readonly filePath?: string
  readonly positionMs?: number
  /** 补帧在播放器中的缩放方式，缺省为 contain。 */
  readonly fit?: 'contain' | 'cover' | 'fill'
}

/** 页面上已挂载的采样组件。 */
export interface AdvMaterialCaptureComponent {
  readonly uiContext: UIContext
  readonly componentId: string
}

/** 指定采样窗口或要直接截图的组件。 */
export interface AdvMaterialCaptureTarget {
  readonly window?: window.Window
  /** 窗口截图时保留此组件的可见区域。 */
  readonly componentId?: string
  /** 截帧时读取已挂载的组件定位信息。 */
  readonly getComponent?: () => AdvMaterialCaptureComponent | undefined
  /** 每次截帧读取播放器的补帧信息。 */
  readonly getVideoSource?: () => AdvMaterialVideoSource | undefined
}

export interface AdvMaterialSnapshot {
  pixels: image.PixelMap
  hasVisibleVideo: boolean
}

interface CaptureArea {
  bounds: common2D.Rect
  visible: common2D.Rect
}

interface MaterialInspectorNode {
  $type?: string
  $ID?: number
  $children?: MaterialInspectorNode[]
}

/** 截取指定窗口或组件。目标离屏、隐藏或窗口不可用时返回 undefined。 */
export async function captureMaterialSnapshot(target: AdvMaterialCaptureTarget,
  inspectVideo: boolean): Promise<AdvMaterialSnapshot | undefined> {
  let component: AdvMaterialCaptureComponent | undefined
  let captureWindow: window.Window
  let componentId: string | undefined
  let windowBounds: common2D.Rect
  let area: CaptureArea | undefined
  let video: AdvMaterialVideoSource | undefined
  let player: CaptureArea | undefined
  try {
    component = target.getComponent?.()
    if (target.getComponent && !component) {
      return undefined
    }
    const windowName = component?.uiContext.getWindowName()
    const targetWindow = windowName ? window.findWindow(windowName) : target.window
    if (!targetWindow?.isWindowShowing()) {
      return undefined
    }
    captureWindow = targetWindow
    const properties = captureWindow.getWindowProperties()
    if (properties.isPrivacyMode || properties.windowRect.width <= 0 || properties.windowRect.height <= 0) {
      return undefined
    }
    windowBounds = imageBounds(properties.windowRect)
    componentId = component?.componentId ?? target.componentId
    area = captureArea(captureWindow, componentId, windowBounds)
  } catch (error) {
    BYLog.printE(error)
    return undefined
  }
  if (!area) {
    return undefined
  }
  const hasVisibleVideo = inspectVideo && containsVisibleVideo(captureWindow, componentId, windowBounds, area.visible)
  try {
    video = target.getVideoSource?.()
    if (video) {
      player = video.componentId === undefined ? area : captureArea(captureWindow, video.componentId, windowBounds)
    }
  } catch (error) {
    // 播放器信息不可用时仍采集可见窗口画面。
    BYLog.printE(error)
  }

  const snapshot = component ?
    await component.uiContext.getComponentSnapshot().get(component.componentId, { waitUntilRenderFinished: true }) :
    await captureWindow.snapshot()
  let pixels: image.PixelMap
  let outputSize: image.Size
  try {
    const size = (await snapshot.getImageInfo()).size
    const region = rectInImage(area.visible, component ? area.bounds : windowBounds, size)
    outputSize = fitImageSize(region.right - region.left, region.bottom - region.top, MaterialImageMaxSide)
    pixels = await renderImageRegion(snapshot, region, outputSize)
  } finally {
    await releasePixelMap(snapshot)
  }

  if (video && player) {
    const clip = intersection(area.visible, player.visible)
    if (clip) {
      await fillBlackVideoRegion(pixels, video, rectInImage(player.bounds, area.visible, outputSize),
        rectInImage(clip, area.visible, outputSize))
    }
  }
  return { pixels, hasVisibleVideo }
}

function captureArea(targetWindow: window.Window, componentId: string | undefined,
  windowBounds: common2D.Rect): CaptureArea | undefined {
  if (componentId === undefined) {
    return { bounds: windowBounds, visible: windowBounds }
  }
  if (!componentId) {
    return undefined
  }
  const uiContext = targetWindow.getUIContext()
  const node = uiContext.getFrameNodeById(componentId)
  return node ? visibleNodeArea(node, uiContext, windowBounds) : undefined
}

function visibleNodeArea(node: FrameNode, uiContext: UIContext, windowBounds: common2D.Rect): CaptureArea | undefined {
  if (!node.isAttached()) {
    return undefined
  }

  const bounds = nodeRect(node, uiContext)
  let visible = intersection(bounds, windowBounds)
  for (let ancestor: FrameNode | null = node; ancestor && visible; ancestor = ancestor.getParent()) {
    if (!ancestor.isVisible() || ancestor.getOpacity() <= 0.01) {
      return undefined
    }
    if (ancestor !== node && ancestor.isClipToFrame()) {
      visible = intersection(visible, nodeRect(ancestor, uiContext))
    }
  }
  return visible ? { bounds, visible } : undefined
}

function containsVisibleVideo(captureWindow: window.Window, componentId: string | undefined, windowBounds: common2D.Rect,
  captureRect: common2D.Rect): boolean {
  try {
    const uiContext = captureWindow.getUIContext()
    const filters = ['id']
    const tree = componentId === undefined ? uiContext.getFilteredInspectorTree(filters) :
      uiContext.getFilteredInspectorTreeById(componentId, 0, filters)
    const pending: MaterialInspectorNode[] = [JSON.parse(tree) as MaterialInspectorNode]
    while (pending.length > 0) {
      const node = pending.pop()
      if (!node) {
        continue
      }
      if ((node.$type === 'Video' || node.$type === 'XComponent') && node.$ID !== undefined) {
        const frameNode = uiContext.getFrameNodeByUniqueId(node.$ID)
        const player = frameNode ? visibleNodeArea(frameNode, uiContext, windowBounds) : undefined
        if (player && intersection(player.visible, captureRect)) {
          return true
        }
      }
      node.$children?.forEach((child) => pending.push(child))
    }
  } catch (error) {
    // 组件树查询失败时仍保留首帧截图。
    BYLog.printE(error)
  }
  return false
}

function nodeRect(node: FrameNode, uiContext: UIContext): common2D.Rect {
  const position = node.getPositionToWindowWithTransform()
  const size = node.getMeasuredSize()
  const left = uiContext.vp2px(position.x)
  const top = uiContext.vp2px(position.y)
  return { left, top, right: left + size.width, bottom: top + size.height }
}

function intersection(first: common2D.Rect, second: common2D.Rect): common2D.Rect | undefined {
  const left = Math.max(first.left, second.left)
  const top = Math.max(first.top, second.top)
  const right = Math.min(first.right, second.right)
  const bottom = Math.min(first.bottom, second.bottom)
  return left < right && top < bottom ? { left, top, right, bottom } : undefined
}

function rectInImage(rect: common2D.Rect, capture: common2D.Rect, size: image.Size): common2D.Rect {
  const scaleX = size.width / (capture.right - capture.left)
  const scaleY = size.height / (capture.bottom - capture.top)
  return {
    left: (rect.left - capture.left) * scaleX,
    top: (rect.top - capture.top) * scaleY,
    right: (rect.right - capture.left) * scaleX,
    bottom: (rect.bottom - capture.top) * scaleY
  }
}

async function fillBlackVideoRegion(pixels: image.PixelMap, source: AdvMaterialVideoSource, bounds: common2D.Rect,
  clip: common2D.Rect): Promise<void> {
  let frame: image.PixelMap | undefined
  try {
    if (!await isMostlyBlack(pixels, clip)) {
      return
    }
    frame = await surfaceFrame(source) ?? await localVideoFrame(source)
    if (!frame) {
      return
    }
    const size = (await frame.getImageInfo()).size
    const canvas = new drawing.Canvas(pixels)
    canvas.clipRect(clip)
    canvas.drawImageRectWithSrc(frame, imageBounds(size), fittedRect(size, bounds, source.fit),
      new drawing.SamplingOptions(drawing.FilterMode.FILTER_MODE_LINEAR))
  } catch (error) {
    // 补帧失败时保留鸿蒙原始窗口截图。
    BYLog.printE(error)
  } finally {
    await releasePixelMap(frame)
  }
}

async function surfaceFrame(source: AdvMaterialVideoSource): Promise<image.PixelMap | undefined> {
  const size = source.surfaceSize
  if (!source.surfaceId || !size || size.width <= 0 || size.height <= 0) {
    return undefined
  }
  let frame: image.PixelMap | undefined
  try {
    frame = await image.createPixelMapFromSurface(source.surfaceId, { x: 0, y: 0, size })
    const info = await frame.getImageInfo()
    if (info.size.width > 1 && info.size.height > 1 && !await isMostlyBlack(frame, imageBounds(info.size))) {
      return frame
    }
  } catch (error) {
    BYLog.printE(error)
  }
  await releasePixelMap(frame)
  return undefined
}

async function localVideoFrame(source: AdvMaterialVideoSource): Promise<image.PixelMap | undefined> {
  const position = source.positionMs
  if (!source.filePath || position === undefined || !Number.isFinite(position) || position < 0) {
    return undefined
  }
  let file: fileIo.File | undefined
  let generator: media.AVImageGenerator | undefined
  try {
    // 独立打开文件描述符，避免与播放中的 AVPlayer 共享读状态。
    file = await fileIo.open(source.filePath, fileIo.OpenMode.READ_ONLY)
    generator = await media.createAVImageGenerator()
    generator.fdSrc = { fd: file.fd }
    return await generator.fetchFrameByTime(Math.round(position * 1000),
      media.AVImageQueryOptions.AV_IMAGE_QUERY_CLOSEST, {})
  } catch (error) {
    BYLog.printE(error)
    return undefined
  } finally {
    try {
      await generator?.release()
    } catch (error) {
      BYLog.printE(error)
    }
    if (file) {
      try {
        await fileIo.close(file)
      } catch (error) {
        BYLog.printE(error)
      }
    }
  }
}

function fittedRect(size: image.Size, bounds: common2D.Rect, fit?: string): common2D.Rect {
  if (fit === 'fill' || size.width <= 0 || size.height <= 0) {
    return bounds
  }
  const scaleX = (bounds.right - bounds.left) / size.width
  const scaleY = (bounds.bottom - bounds.top) / size.height
  const scale = fit === 'cover' ? Math.max(scaleX, scaleY) : Math.min(scaleX, scaleY)
  const width = size.width * scale
  const height = size.height * scale
  const left = (bounds.left + bounds.right - width) / 2
  const top = (bounds.top + bounds.bottom - height) / 2
  return { left, top, right: left + width, bottom: top + height }
}
