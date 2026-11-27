import { systemDateTime } from '@kit.BasicServicesKit'
import { BYUtil } from '../../../basic/BYUtil'
import { AdvanceAdCacheManager } from '../../cache/AdvanceAdCacheManager'
import { AdvConfigCacheManager } from '../../cache/AdvConfigCacheManager'
import { AdvanceAdLoadConfig } from '../../config/AdvanceAdConfig'
import { AdvanceAdnReportTKEventType } from '../../define/AdvanceDefine'
import { AdvanceError, ADV_ERR_ADN_TIMEOUT, ADV_ERR_CUSTOM_ADN_LOAD_FAILED } from '../../define/AdvanceError'
import { AdvanceAdType } from '../../model/AdvanceAdInfo'
import { AdvanceStrategyModel, AdvanceSupplierModel } from '../../model/AdvanceNetModel'
import { AdvanceStrategyRequest } from '../../net/AdvanceStrategyRequest'
import { AdvFrequencyControlManager } from '../../utils/AdvFrequencyControlManager'
import { AdvanceAdnUtil } from '../AdvanceUtil'
import { AdvanceADNManager } from '../adn/AdvanceADNManager'
import {
  AdvanceCommonAdapter,
  AdvanceCommonBannerAdapter,
  AdvanceCommonInterstitialAdapter,
  AdvanceCommonNativeExpressAdapter,
  AdvanceCommonRenderFeedAdapter,
  AdvanceCommonRewardVideoAdapter,
  AdvanceCommonSplashAdapter
} from '../adn/AdvanceCommonAdapter'

/** 管理各广告位消费后的自动预加载任务。 */
export class AdvAutoLoadManager {
  private static activeTasks: Set<string> = new Set()

  /**
   * 在当前展示或渲染调用结束后，为已消费的渠道补充一条广告缓存。
   * @param adConfig 当前广告位的加载配置。
   * @param supplier 已消费的渠道广告源。
   * @param adType 广告位类型。
   */
  static schedulePreload(adConfig: AdvanceAdLoadConfig, supplier: AdvanceSupplierModel, adType: AdvanceAdType): void {
    const placementId = adConfig.placementId
    const sdkId = supplier.sdk_id
    if (!placementId || !sdkId || !supplier.enable_cache) {
      return
    }

    const config: AdvanceAdLoadConfig = {
      placementId: placementId,
      adWidth: adConfig.adWidth,
      adHeight: adConfig.adHeight,
      rewardVideoModel: adConfig.rewardVideoModel
    }
    // 先让当前调用和媒体回调完成，其他请求可能在此期间填充共享缓存。
    setTimeout(() => {
      AdvAutoLoadManager.preload(config, sdkId, adType)
    }, 0)
  }

  private static preload(config: AdvanceAdLoadConfig, sdkId: string, adType: AdvanceAdType): void {
    const placementId = config.placementId
    const key = `${placementId.length}:${placementId}:${sdkId.length}:${sdkId}:${adType}`
    if (AdvAutoLoadManager.activeTasks.has(key) || AdvanceAdCacheManager.getAdCacheModelFromCachedKey(sdkId)) {
      return
    }
    if (AdvFrequencyControlManager.consumePreloadRequestCountForAdspotId(placementId)) {
      return
    }

    config.reqId = BYUtil.getReqID()
    AdvAutoLoadManager.activeTasks.add(key)
    const task = new AdvAutoLoadTask(config, sdkId, adType, () => {
      AdvAutoLoadManager.activeTasks.delete(key)
    })
    task.start()
  }
}

type AdvAutoLoadAdapter = AdvanceCommonSplashAdapter | AdvanceCommonBannerAdapter | AdvanceCommonInterstitialAdapter |
  AdvanceCommonRewardVideoAdapter | AdvanceCommonNativeExpressAdapter | AdvanceCommonRenderFeedAdapter

class AdvAutoLoadTask {
  private finished: boolean = false
  private timeoutId: number = 0
  private adapter?: AdvAutoLoadAdapter
  private loadTimestamp: number = systemDateTime.getTime()
  private config: AdvanceAdLoadConfig
  private sdkId: string
  private adType: AdvanceAdType
  private onFinish: () => void

  constructor(config: AdvanceAdLoadConfig, sdkId: string, adType: AdvanceAdType, onFinish: () => void) {
    this.config = config
    this.sdkId = sdkId
    this.adType = adType
    this.onFinish = onFinish
  }

  start(): void {
    const placementId = this.config.placementId
    const cachedStrategy = AdvConfigCacheManager.strategyForAdspot(placementId)
    if (cachedStrategy) {
      this.loadSupplier(cachedStrategy)
    }

    // 缓存策略命中后直接执行，实时策略只用于更新下次请求的缓存。
    AdvanceStrategyRequest.requestAdStrategy(this.config, (error, strategy) => {
      if (error || !strategy) {
        if (!cachedStrategy) {
          this.finish()
        }
        return
      }
      if (strategy.setting.enable_strategy_cache === 1) {
        AdvConfigCacheManager.cacheStrategy(placementId, strategy)
      }
      if (!cachedStrategy) {
        this.loadSupplier(strategy)
      }
    })
  }

  private async loadSupplier(strategy: AdvanceStrategyModel): Promise<void> {
    if (this.finished) {
      return
    }
    const supplier = strategy.suppliers.find((item: AdvanceSupplierModel) => item.sdk_id === this.sdkId &&
      Boolean(item.enable_cache))
    if (!supplier) {
      this.finish()
      return
    }

    AdvanceAdnUtil.reportAdnEvent(AdvanceAdnReportTKEventType.loaded, supplier, this.loadTimestamp)
    this.timeoutId = setTimeout(() => {
      this.fail(supplier, new AdvanceError(ADV_ERR_ADN_TIMEOUT, '渠道广告预加载超时'))
    }, strategy.setting.parallel_timeout)

    try {
      const initError = await AdvanceADNManager.loadADN(supplier)
      if (this.finished) {
        return
      }
      if (initError) {
        this.fail(supplier, initError)
        return
      }
      AdvanceAdnUtil.reportAdnEvent(AdvanceAdnReportTKEventType.loadend, supplier, this.loadTimestamp)

      // 策略请求或渠道初始化期间已补充缓存时，直接结束本次渠道预加载。
      const cacheModel = AdvanceAdCacheManager.getAdCacheModelFromCachedKey(this.sdkId)
      const frequencyError = AdvFrequencyControlManager.consumePreloadRequestCountForSupplier(supplier,
        cacheModel !== undefined)
      if (frequencyError) {
        this.fail(supplier, frequencyError)
        return
      }
      if (cacheModel) {
        this.finish()
        return
      }
      const unitData = AdvanceAdnUtil.createAdnUnitData(supplier, this.config, this.adType, strategy.server_reward)
      const adapter = await AdvanceADNManager.generateAdnAdapter(unitData)
      if (this.finished) {
        return
      }
      if (AdvanceAdCacheManager.getAdCacheModelFromCachedKey(this.sdkId)) {
        this.finish()
        return
      }
      if (!adapter) {
        this.fail(supplier, new AdvanceError(ADV_ERR_CUSTOM_ADN_LOAD_FAILED, '获取预加载渠道 Adapter 失败'))
        return
      }
      this.adapter = adapter as AdvAutoLoadAdapter
      this.bindLoadBridge(adapter, supplier)
      adapter.adapter_loadAd()
    } catch (error) {
      this.fail(supplier, new AdvanceError(ADV_ERR_CUSTOM_ADN_LOAD_FAILED, `渠道广告预加载异常 ${error.message}`))
    }
  }

  private bindLoadBridge(adapter: AdvanceCommonAdapter, supplier: AdvanceSupplierModel): void {
    const loaded = (sender: AdvanceCommonAdapter, price: number): void => {
      if (this.finished || sender !== this.adapter) {
        return
      }
      this.finish()
      if (supplier.is_head_bidding && price > 0) {
        supplier.sdk_price = price
      }
      AdvanceAdnUtil.reportAdnEvent(AdvanceAdnReportTKEventType.succeed, supplier, this.loadTimestamp)
      AdvanceAdCacheManager.cacheAdIfAbsent(sender, price, supplier.cache_timeout, this.config.reqId ?? '', this.sdkId)
    }
    const failed = (sender: AdvanceCommonAdapter, error: AdvanceError): void => {
      if (sender === this.adapter) {
        this.fail(supplier, error)
      }
    }
    // 预加载仅处理渠道加载结果，展示相关回调由后续命中缓存的广告对象接管。
    const ignore = (): void => {}
    switch (this.adType) {
      case AdvanceAdType.splash:
        (adapter as AdvanceCommonSplashAdapter).adapter_setSplashBridge({
          splash_didAdLoaded: loaded,
          splash_didAdLoadFailed: failed,
          splash_didAdShow: ignore,
          splash_didAdShowFailed: ignore,
          splash_didAdClick: ignore,
          splash_didAdClose: ignore
        })
        break
      case AdvanceAdType.banner:
        (adapter as AdvanceCommonBannerAdapter).adapter_setBannerBridge({
          banner_didAdLoaded: loaded,
          banner_didAdLoadFailed: failed,
          banner_didAdShow: ignore,
          banner_didAdShowFailed: ignore,
          banner_didAdClick: ignore,
          banner_didAdClose: ignore
        })
        break
      case AdvanceAdType.interstitial:
        (adapter as AdvanceCommonInterstitialAdapter).adapter_setInterstitialBridge({
          interstitial_didAdLoaded: loaded,
          interstitial_didAdLoadFailed: failed,
          interstitial_didAdShow: ignore,
          interstitial_didAdShowFailed: ignore,
          interstitial_didAdClick: ignore,
          interstitial_didAdClose: ignore
        })
        break
      case AdvanceAdType.rewardVideo:
        (adapter as AdvanceCommonRewardVideoAdapter).adapter_setRewardVideoBridge({
          rewardVideo_didAdLoaded: loaded,
          rewardVideo_didAdLoadFailed: failed,
          rewardVideo_didAdShow: ignore,
          rewardVideo_didAdShowFailed: ignore,
          rewardVideo_didAdClick: ignore,
          rewardVideo_didAdClose: ignore,
          rewardVideo_didAdReward: ignore,
          rewardVideo_didAdVideoPlayEnd: ignore
        })
        break
      case AdvanceAdType.nativeExpress:
        (adapter as AdvanceCommonNativeExpressAdapter).adapter_setNativeExpressBridge({
          nativeExpress_didAdLoaded: loaded,
          nativeExpress_didAdLoadFailed: failed,
          nativeExpress_didAdRenderSuccess: ignore,
          nativeExpress_didAdRenderFail: ignore,
          nativeExpress_didAdShow: ignore,
          nativeExpress_didAdClick: ignore,
          nativeExpress_didAdClose: ignore,
          nativeExpress_didAdVideoPlayStart: ignore,
          nativeExpress_didAdVideoPlayEnd: ignore,
          nativeExpress_didAdVideoPlayFailed: ignore
        })
        break
      case AdvanceAdType.renderFeed:
        (adapter as AdvanceCommonRenderFeedAdapter).adapter_setRenderFeedBridge({
          renderFeed_didAdLoaded: loaded,
          renderFeed_didAdLoadFailed: failed,
          renderFeed_didAdRenderSuccess: ignore,
          renderFeed_didAdRenderFail: ignore,
          renderFeed_didAdShow: ignore,
          renderFeed_didAdClick: ignore,
          renderFeed_didAdVideoPlayStart: ignore,
          renderFeed_didAdVideoPlayEnd: ignore,
          renderFeed_didAdVideoPlayFailed: ignore
        })
        break
      default:
        throw new Error('不支持的预加载广告类型')
    }
  }

  private fail(supplier: AdvanceSupplierModel, error: AdvanceError): void {
    if (this.finished) {
      return
    }
    this.finish()
    AdvanceAdnUtil.reportAdnEvent(AdvanceAdnReportTKEventType.failed, supplier, this.loadTimestamp, error)
  }

  private finish(): void {
    if (this.finished) {
      return
    }
    this.finished = true
    clearTimeout(this.timeoutId)
    if (this.adapter) {
      this.adapter.bridge = undefined
      this.adapter = undefined
    }
    this.onFinish()
  }
}
