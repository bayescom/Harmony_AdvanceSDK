import { AdvanceAdBase } from '../AdvanceAdBase';
import { AdvanceRewardVideoListener } from '../AdvanceAdOpenListener';
import { window } from '@kit.ArkUI';
import { BYApp } from '../../../basic/BYApp';
import { AdvanceAdnLoadAdState, AdvanceAdnReportTKEventType } from '../../define/AdvanceDefine';
import { AdvanceAdLoadConfig } from '../../config/AdvanceAdConfig';
import { AdvanceAdInfo, AdvRewardCallbackInfo, AdvanceError, BYLog, ADV_ERR_AD_Invalid_Expired } from '../../../../../../../Index';
import { AdvanceCommonRewardVideoAdapter } from '../adn/AdvanceCommonAdapter';
import { AdvanceCommonRewardVideoAdapterBridge } from '../adn/AdvanceCommonRewardVideoAdapterBridge';
import { AdvanceAdCacheManager } from '../../cache/AdvanceAdCacheManager';
import { AdvanceAdType } from '../../model/AdvanceAdInfo';

export class AdvanceRewardVideo extends AdvanceAdBase {
  constructor(option: AdvanceAdLoadConfig) {
    super(option)
    this.adSlotType = AdvanceAdType.rewardVideo
  }

  protected mListener?: AdvanceRewardVideoListener

  // 广告策略加载失败
  protected override loadStrategyFailed(err: AdvanceError): void {
    this.mListener?.onAdLoadFailed(err)
    this.destroyAdapters()
  }

  // 加载某一个渠道对象
  protected override loadAnyAdnAdapter(adapter: AdvanceCommonRewardVideoAdapter): void {
    adapter.adapter_setRewardVideoBridge(this.bridge)
    if (adapter.isFromCache) {
      this.bridge.rewardVideo_didAdLoaded(adapter, adapter.price)
    } else {
      adapter.adapter_loadAd()
    }
  }

  // 所有Bidding渠道返回广告失败
  protected override allAdnLoadAdFailed(err: AdvanceError): void {
    BYLog.debug(`渠道广告全部加载失败: err = ${err.toString()}`)
    this.mListener?.onAdLoadFailed(err)
    this.destroyAdapters()
  }

  // Bidding成功
  protected override adnBidWin(adInfo: AdvanceAdInfo): void {
    this.mListener?.onAdLoaded(adInfo)
  }

  setAdListener(listener: AdvanceRewardVideoListener) {
    this.mListener = listener
  }

  isAdValid(): boolean {
    const valid = this.winAdapter?.adapter_isAdValid() ?? true
    if (!valid) {
      this.bridge.rewardVideo_didAdShowFailed(this.winAdapter as AdvanceCommonRewardVideoAdapter, new AdvanceError(ADV_ERR_AD_Invalid_Expired, '广告展示前广告已失效过期'))
    }
    return valid
  }

  loadAd() {
    this.loadStrategy()
  }

  showAd(windowStage?: window.WindowStage) {
    const adapter = this.winAdapter as AdvanceCommonRewardVideoAdapter
    const supplier = this.matchSupplier(adapter)
    const frequencyError = this.displayFrequencyError(supplier)
    if (frequencyError) {
      this.bridge.rewardVideo_didAdShowFailed(adapter, frequencyError)
      return
    }
    // 发起展示即删除缓存，无需等待曝光回调。
    AdvanceAdCacheManager.removeAdCacheModelFromCachedKey(supplier.sdk_id, adapter)
    this.scheduleAutoLoadIfNeeded(supplier)
    if (!this.isAdValid()) {
      return;
    }
    if (!windowStage) {
      windowStage = BYApp.getWindowStage()
    }
    this.materialCaptureWindowStage = windowStage
    adapter?.adapter_showAd(windowStage)
  }

  protected bridge: AdvanceCommonRewardVideoAdapterBridge = {
    rewardVideo_didAdLoaded: (adapter: AdvanceCommonRewardVideoAdapter, price: number) => {
      let supplier = this.matchSupplier(adapter)
      if (supplier.enable_cache && !adapter.isFromCache) {
        AdvanceAdCacheManager.cacheAdIfAbsent(adapter, price, supplier.cache_timeout,
          this.adConfig.reqId ?? '', supplier.sdk_id)
      }
      if (!this.checkAdnLoadFrequency(supplier)) {
        return
      }
      this.setECPMIfNeeded(supplier, price)
      this.checkTarget(supplier, AdvanceAdnLoadAdState.success)
    },
    rewardVideo_didAdLoadFailed: (adapter: AdvanceCommonRewardVideoAdapter, error: AdvanceError) => {
      let supplier = this.matchSupplier(adapter)
      this.checkTarget(supplier, AdvanceAdnLoadAdState.failed, error)
    },
    rewardVideo_didAdShow: (adapter: AdvanceCommonRewardVideoAdapter) => {
      const supplier = this.matchSupplier(adapter)
      if (this.recordAdImpression(supplier)) {
        this.startMaterialInspection(supplier)
      }
      this.reportAdnTask(AdvanceAdnReportTKEventType.exposed, supplier)
      this.mListener?.onAdShow()
    },
    rewardVideo_didAdShowFailed: (adapter: AdvanceCommonRewardVideoAdapter, error: AdvanceError) => {
      let supplier = this.matchSupplier(adapter)
      this.reportAdnTask(AdvanceAdnReportTKEventType.failed, supplier, error)
      this.mListener?.onAdShowFailed(error)
      // 销毁各渠道Adapter对象
      this.destroyAdapters()
    },
    rewardVideo_didAdClick: (adapter: AdvanceCommonRewardVideoAdapter) => {
      const supplier = this.matchSupplier(adapter)
      this.recordAdClick(supplier)
      this.reportAdnTask(AdvanceAdnReportTKEventType.clicked, supplier)
      this.mListener?.onAdClick()
    },
    rewardVideo_didAdClose: (adapter: AdvanceCommonRewardVideoAdapter) => {
      this.finishMaterialInspection()
      this.mListener?.onAdClose()
      // 销毁各渠道Adapter对象
      this.destroyAdapters()
    },
    rewardVideo_didAdReward: (adapter: AdvanceCommonRewardVideoAdapter) => {
      let supplier = this.matchSupplier(adapter)
      this.verifyRewardVideo(this.adConfig.rewardVideoModel, supplier, this.adConfig.placementId, (rewardInfo?: AdvRewardCallbackInfo, error?: AdvanceError) => {
        if (error === undefined) {
          this.mListener?.onAdRewardSuccess(rewardInfo!)
        } else {
          this.mListener?.onAdServerRewardFail(error)
        }
      })
    },
    rewardVideo_didAdVideoPlayEnd: (adapter: AdvanceCommonRewardVideoAdapter) => {
      if (this.mListener?.onVideoPlayEnd) {
        this.mListener?.onVideoPlayEnd()
      }
    }
  }

}
