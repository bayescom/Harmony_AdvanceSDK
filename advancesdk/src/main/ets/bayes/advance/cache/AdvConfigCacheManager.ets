import fs from '@ohos.file.fs'
import { util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { AdvanceSetting } from '../config/AdvanceSetting'
import { AdvanceStrategyModel } from '../model/AdvanceNetModel'
import { BYApp } from '../../basic/BYApp'
import { BYLog } from '../../basic/BYLog'
import { BYPreferencesUtil } from '../../basic/cache/BYPreferencesUtil'
import { BYFileUtil } from '../../basic/util/BYFileUtil'

export interface AdvanceSDKConfig {
  // 按广告位 ID 索引的频控配置。
  adspot_configs?: Record<string, AdvanceAdspotConfig>
  // 素材巡检配置；服务端未下发时保持关闭。
  material_inspection_config?: AdvMaterialInspectionConfig
}

// 频控值为 0 或未下发时表示不限制。
export interface AdvanceAdspotConfig {
  adspot_id?: string
  req_interval?: number // 两次真实广告请求之间的最小间隔（ms）
  req_limit?: number // 日请求次数上限
  imp_limit?: number // 日有效曝光次数上限
  click_limit?: number // 日点击次数上限
}

export interface AdvMaterialInspectionConfig {
  enable?: number // 是否启用，缺省值为 0
  exposure_sample_rate?: number // 曝光采样比例，缺省值为 0.01
  capture_delay_ms?: number // 曝光后首次采样延迟（ms），缺省值为 1000
  image_max_size?: number // 单张上传图片大小上限（KB），缺省值为 500
}

interface AdvanceStrategyCacheEntry {
  expiresAt: number
  strategy: AdvanceStrategyModel
}

const AdvanceSDKConfigKey = 'AdvanceSDKConfigKey'

export class AdvConfigCacheManager {
  static cacheSDKConfig(config: AdvanceSDKConfig, appId: string = AdvanceSetting.get().appId): void {
    const key = `${AdvanceSDKConfigKey}${appId}`
    const jsonString = JSON.stringify(config)
    BYPreferencesUtil.putSync(key, jsonString)
  }

  static sdkConfig(): AdvanceSDKConfig | undefined {
    const key = `${AdvanceSDKConfigKey}${AdvanceSetting.get().appId}`
    const jsonString = BYPreferencesUtil.getStringSync(key)
    if (jsonString) {
      return JSON.parse(jsonString) as AdvanceSDKConfig
    }
    return undefined
  }

  /** 读取缓存中的素材巡检配置。服务端未下发时返回 undefined。 */
  static materialInspectionConfig(): AdvMaterialInspectionConfig | undefined {
    const config = AdvConfigCacheManager.sdkConfig()?.material_inspection_config
    if (!config) {
      return undefined
    }
    return {
      enable: config.enable ?? 0,
      exposure_sample_rate: config.exposure_sample_rate ?? 0.01,
      capture_delay_ms: config.capture_delay_ms ?? 1000,
      image_max_size: config.image_max_size ?? 500
    }
  }

  static cacheStrategy(placementId: string, strategy: AdvanceStrategyModel): void {
    const duration = strategy.setting.strategy_cache_duration
    if (!Number.isFinite(duration) || duration <= 0) {
      return
    }

    let temporaryPath: string | undefined
    try {
      const path = AdvConfigCacheManager.strategyFilePath(placementId)
      if (!path) {
        return
      }
      const entry: AdvanceStrategyCacheEntry = {
        expiresAt: systemDateTime.getTime() + duration * 1000,
        strategy: strategy
      }
      const contents = util.TextEncoder.create().encodeInto(JSON.stringify(entry))
      // 写完再替换，写入失败时保留上一份策略。
      temporaryPath = `${path}.${util.generateRandomUUID()}.tmp`
      const file = fs.openSync(temporaryPath, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      try {
        if (fs.writeSync(file.fd, contents.buffer) !== contents.byteLength) {
          throw new Error('策略缓存写入不完整')
        }
      } finally {
        fs.closeSync(file)
      }
      fs.renameSync(temporaryPath, path)
      temporaryPath = undefined
    } catch (e) {
      BYLog.printE(e)
    } finally {
      if (temporaryPath) {
        BYFileUtil.getInstance().deleteFileSync(temporaryPath)
      }
    }
  }

  static strategyForAdspot(placementId: string): AdvanceStrategyModel | undefined {
    try {
      const path = AdvConfigCacheManager.strategyFilePath(placementId)
      if (!path || !fs.accessSync(path)) {
        return undefined
      }
      const contents = fs.readTextSync(path)
      try {
        const entry = JSON.parse(contents) as AdvanceStrategyCacheEntry
        if (Number.isFinite(entry.expiresAt) && entry.expiresAt > systemDateTime.getTime()) {
          // 每次重新构造模型，竞价时对策略分组和渠道状态的修改不会影响下一次读取。
          const strategy = AdvanceStrategyModel.fromJson(entry.strategy)
          if (strategy.code == 200 && strategy.suppliers.length) {
            return strategy
          }
        }
      } catch (e) {
        BYLog.printE(e)
      }
      fs.unlinkSync(path)
    } catch (e) {
      BYLog.printE(e)
    }
    return undefined
  }

  private static strategyFilePath(placementId: string): string | undefined {
    const appId = AdvanceSetting.get().appId
    if (!appId || !placementId) {
      return undefined
    }
    const key = encodeURIComponent(`${appId.length}:${appId}:${placementId}`)
    return `${BYApp.getApplicationContext().cacheDir}/AdvanceStrategyCache-${key}.json`
  }
}
