import { util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { image } from '@kit.ImageKit'
import { BYLog } from '../../../basic/BYLog'
import { BYSetting } from '../../../basic/BYSetting'
import { AdvConfigCacheManager, AdvMaterialInspectionConfig } from '../../cache/AdvConfigCacheManager'
import { AdvNetworkImageFile } from '../../model/AdvImageUploadResult'
import AdvanceNetwork from '../../net/AdvanceNetwork'
import { AdvMaterialSignature, prepareMaterialImage, registerMaterialFingerprint, releasePixelMap,
  removeMaterialFingerprint } from './AdvMaterialImage'
import { AdvMaterialCaptureTarget, AdvMaterialSnapshot, captureMaterialSnapshot } from './AdvMaterialSnapshot'

export { AdvMaterialCaptureComponent, AdvMaterialCaptureTarget, AdvMaterialVideoSource } from './AdvMaterialSnapshot'

const DefaultCaptureDelayMs = 1000
const VideoFrameIntervalMs = 2000
const VideoFrameCount = 3

/** 一次素材巡检采样的最终状态。 */
export enum AdvMaterialCaptureStatus {
  uploaded,
  duplicate,
  samplingSkipped,
  uploadFailed,
  disabled,
  invalidConfiguration,
  invalidInput,
  alreadyStarted,
  captureStopped,
  applicationInactive,
  viewUnavailable,
  captureFailed,
  imageProcessingFailed
}

/** 采样结果。上传成功时 urls 按截帧顺序返回图片地址。 */
export class AdvMaterialCaptureResult {
  readonly status: AdvMaterialCaptureStatus
  readonly sampleId?: string
  readonly urls: string[]

  constructor(status: AdvMaterialCaptureStatus, sampleId?: string, urls: string[] = []) {
    this.status = status
    this.sampleId = sampleId
    this.urls = urls.slice()
  }

  /** 未上传的原因。成功时返回 undefined。 */
  get reason(): string | undefined {
    switch (this.status) {
      case AdvMaterialCaptureStatus.uploaded: return undefined
      case AdvMaterialCaptureStatus.duplicate: return '重复素材'
      case AdvMaterialCaptureStatus.samplingSkipped: return '未命中采样率'
      case AdvMaterialCaptureStatus.uploadFailed: return '图片上传失败'
      case AdvMaterialCaptureStatus.disabled: return '素材巡检配置未开启'
      case AdvMaterialCaptureStatus.invalidConfiguration: return '素材巡检配置无效'
      case AdvMaterialCaptureStatus.invalidInput: return '采样视图或广告源 ID 无效'
      case AdvMaterialCaptureStatus.alreadyStarted: return '采样任务已开始或结束'
      case AdvMaterialCaptureStatus.captureStopped: return '首次截帧前广告已结束'
      case AdvMaterialCaptureStatus.applicationInactive: return '采样时应用不在前台'
      case AdvMaterialCaptureStatus.viewUnavailable: return '采样视图已离屏、隐藏或不可见'
      case AdvMaterialCaptureStatus.captureFailed: return '截图失败'
      case AdvMaterialCaptureStatus.imageProcessingFailed: return '图片压缩失败'
    }
    return '未知采样状态'
  }
}

interface AdvMaterialFrame {
  index: number
  capturedAt: number
  pixels: image.PixelMap
}

/** 每个实例处理一次曝光的采样、截图、去重和图片上传。 */
export class AdvMaterialCaptureManager {
  private started: boolean = false
  private stopped: boolean = false
  private cancelPendingFrame?: () => void

  /**
   * 曝光后在 UI 线程调用。首帧采样时检查渲染树，发现可见视频组件时再采两帧。
   * @param target 采样窗口或窗口内的组件
   * @param adnSourceId 广告源 ID，用于同源素材去重
   * @returns 本次采样与图片上传的最终结果
   */
  async startCaptureIfNeeded(target: AdvMaterialCaptureTarget | undefined,
    adnSourceId: string): Promise<AdvMaterialCaptureResult> {
    if (this.started || this.stopped) {
      return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.alreadyStarted)
    }
    this.started = true
    if (!target || (!target.window && !target.getComponent) || !adnSourceId) {
      return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.invalidInput)
    }

    let config: AdvMaterialInspectionConfig | undefined
    try {
      config = AdvConfigCacheManager.materialInspectionConfig()
    } catch (error) {
      BYLog.printE(error)
      return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.invalidConfiguration)
    }
    if (config?.enable !== 1) {
      return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.disabled)
    }
    const sampleRate = config.exposure_sample_rate
    // const sampleRate = 1.0
    const maxImageSize = config.image_max_size
    if (sampleRate === undefined || !Number.isFinite(sampleRate) || sampleRate < 0 || sampleRate > 1 ||
      maxImageSize === undefined || !Number.isFinite(maxImageSize) || maxImageSize <= 0) {
      return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.invalidConfiguration)
    }
    if (Math.random() >= sampleRate) {
      return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.samplingSkipped)
    }

    const delay = config.capture_delay_ms ?? DefaultCaptureDelayMs
    const captureDelay = delay >= 0 && Number.isFinite(delay) ? delay : DefaultCaptureDelayMs
    const sampleId = util.generateRandomUUID()
    const frames: AdvMaterialFrame[] = []
    let noFrameStatus = AdvMaterialCaptureStatus.captureFailed
    let frameCount = 1
    const startedAt = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)
    for (let index = 0; index < frameCount; index++) {
      const dueAt = startedAt + captureDelay + index * VideoFrameIntervalMs
      await this.waitForFrame(Math.max(0, dueAt - systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)))
      if (this.stopped) {
        noFrameStatus = AdvMaterialCaptureStatus.captureStopped
        break
      }
      if (!BYSetting.get().isAppForeground) {
        noFrameStatus = AdvMaterialCaptureStatus.applicationInactive
        break
      }

      const capturedAt = Date.now()
      try {
        const snapshot = await this.captureFrame(target, index === 0)
        if (this.stopped || !BYSetting.get().isAppForeground) {
          await releasePixelMap(snapshot?.pixels)
          noFrameStatus = this.stopped ? AdvMaterialCaptureStatus.captureStopped :
            AdvMaterialCaptureStatus.applicationInactive
          break
        }
        if (!snapshot) {
          noFrameStatus = AdvMaterialCaptureStatus.viewUnavailable
          break
        }
        frames.push({ index, capturedAt, pixels: snapshot.pixels })
        if (index === 0 && snapshot.hasVisibleVideo) {
          frameCount = VideoFrameCount
        }
      } catch (error) {
        BYLog.printE(error)
      }
    }
    if (frames.length === 0) {
      return new AdvMaterialCaptureResult(noFrameStatus, sampleId)
    }
    return this.uploadFrames(frames, adnSourceId, sampleId, maxImageSize * 1024)
  }

  /** 停止后续截帧，按实际采到的帧数处理并上传。 */
  finishCapture(): void {
    this.stopped = true
    this.cancelPendingFrame?.()
  }

  private waitForFrame(delay: number): Promise<void> {
    return new Promise<void>((resolve) => {
      const timer = setTimeout(() => {
        this.cancelPendingFrame = undefined
        resolve()
      }, delay)
      this.cancelPendingFrame = () => {
        clearTimeout(timer)
        this.cancelPendingFrame = undefined
        resolve()
      }
    })
  }

  private captureFrame(target: AdvMaterialCaptureTarget, inspectVideo: boolean): Promise<AdvMaterialSnapshot | undefined> {
    return new Promise<AdvMaterialSnapshot | undefined>((resolve, reject) => {
      this.cancelPendingFrame = () => {
        this.cancelPendingFrame = undefined
        resolve(undefined)
      }
      captureMaterialSnapshot(target, inspectVideo).then((snapshot) => {
        if (this.stopped) {
          // 原生截图可能在结束采样后返回，及时释放迟到的图像。
          releasePixelMap(snapshot?.pixels)
          return
        }
        this.cancelPendingFrame = undefined
        resolve(snapshot)
      }, (error: Error) => {
        this.cancelPendingFrame = undefined
        reject(error)
      })
    })
  }

  private async uploadFrames(frames: AdvMaterialFrame[], adnSourceId: string, sampleId: string,
    maxImageBytes: number): Promise<AdvMaterialCaptureResult> {
    const files: AdvNetworkImageFile[] = []
    const signatures: AdvMaterialSignature[] = []
    let capturedAt = frames[0].capturedAt
    for (const frame of frames) {
      try {
        const prepared = await prepareMaterialImage(frame.pixels, maxImageBytes)
        if (prepared) {
          if (files.length === 0) {
            capturedAt = frame.capturedAt
          }
          files.push({ data: prepared.jpeg, fileName: sampleId + '_' + frame.index + '.jpg' })
          signatures.push(prepared.signature)
        }
      } catch (error) {
        BYLog.printE(error)
      } finally {
        await releasePixelMap(frame.pixels)
      }
    }
    if (files.length === 0) {
      return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.imageProcessingFailed, sampleId)
    }
    const fingerprint = registerMaterialFingerprint(adnSourceId, signatures, capturedAt)
    if (!fingerprint) {
      return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.duplicate, sampleId)
    }
    try {
      const result = await AdvanceNetwork.shared().uploadImageFiles(files)
      const urls = result.urls
      if (result.code === 200 && (result.fail_count ?? 0) === 0 &&
        Array.isArray(urls) && urls.length === files.length && urls.every((url) => typeof url === 'string' && !!url)) {
        return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.uploaded, sampleId, urls)
      }
    } catch (error) {
      BYLog.printE(error)
    }
    removeMaterialFingerprint(fingerprint)
    return new AdvMaterialCaptureResult(AdvMaterialCaptureStatus.uploadFailed, sampleId)
  }
}
