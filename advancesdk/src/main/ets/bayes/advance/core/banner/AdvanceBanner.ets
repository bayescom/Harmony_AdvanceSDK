import { AdvanceAdBase } from '../AdvanceAdBase';
import { AdvanceBannerListener } from '../AdvanceAdOpenListener';
import { NodeController } from '@kit.ArkUI';
import { AdvanceAdnLoadAdState, AdvanceAdnReportTKEventType } from '../../define/AdvanceDefine';
import { AdvanceAdLoadConfig } from '../../config/AdvanceAdConfig';
import { AdvanceCommonBannerAdapter } from '../adn/AdvanceCommonAdapter';
import { AdvanceAdInfo, AdvanceError, BYApp, BYLog, ADV_ERR_AD_Invalid_Expired } from '../../../../../../../Index';
import { AdvanceCommonBannerAdapterBridge } from '../adn/AdvanceCommonBannerAdapterBridge';
import { AdvanceAdCacheManager } from '../../cache/AdvanceAdCacheManager';
import { AdvanceAdType } from '../../model/AdvanceAdInfo';
import { AdvMaterialCaptureNodeController } from '../../utils/MaterialInspection/AdvMaterialCaptureNodeController';

export class AdvanceBanner extends AdvanceAdBase {
  constructor(option: AdvanceAdLoadConfig) {
    super(option)
    this.adSlotType = AdvanceAdType.banner
  }

  protected mListener?: AdvanceBannerListener
  private materialCaptureController?: AdvMaterialCaptureNodeController

  // 广告策略加载失败
  protected override loadStrategyFailed(err: AdvanceError): void {
    this.mListener?.onAdLoadFailed(err)
    this.destroyAdapters()
  }

  // 加载某一个渠道对象
  protected override loadAnyAdnAdapter(adapter: AdvanceCommonBannerAdapter): void {
    adapter.adapter_setBannerBridge(this.bridge)
    if (adapter.isFromCache) {
      this.bridge.banner_didAdLoaded(adapter, adapter.price)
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
    const adapter = this.winAdapter as AdvanceCommonBannerAdapter
    const supplier = this.matchSupplier(adapter)
    // 竞胜后即将渲染，先移除缓存，避免后续请求复用当前 Adapter。
    AdvanceAdCacheManager.removeAdCacheModelFromCachedKey(supplier.sdk_id, adapter)
    this.scheduleAutoLoadIfNeeded(supplier)
    this.mListener?.onAdLoaded(adInfo)
    // 竞胜的广告源渲染广告
    adapter.adapter_render(BYApp.getUIContext())
  }

  setAdListener(listener: AdvanceBannerListener) {
    this.mListener = listener
  }

  isAdValid(): boolean {
    const valid = this.winAdapter?.adapter_isAdValid() ?? true
    if (!valid) {
      this.bridge.banner_didAdShowFailed(this.winAdapter as AdvanceCommonBannerAdapter, new AdvanceError(ADV_ERR_AD_Invalid_Expired, '广告展示前广告已失效过期'))
    }
    return valid
  }

  loadAd() {
    this.loadStrategy()
  }

  getAdComponent(): NodeController | undefined {
    const adapter = this.winAdapter as AdvanceCommonBannerAdapter
    const frequencyError = this.displayFrequencyError(this.matchSupplier(adapter))
    if (frequencyError) {
      this.bridge.banner_didAdShowFailed(adapter, frequencyError)
      return undefined
    }
    const controller = adapter?.adapter_getAdComponent()
    if (!controller) {
      return undefined
    }
    if (this.materialCaptureController?.adController !== controller) {
      this.materialCaptureController = new AdvMaterialCaptureNodeController(controller)
    }
    return this.materialCaptureController
  }

  getAcceptWidth(): number {
    return this.adConfig.adWidth ?? 0
  }

  getAcceptHeight(): number {
    return this.adConfig.adHeight ?? 0
  }

  protected bridge: AdvanceCommonBannerAdapterBridge = {
    banner_didAdLoaded: (adapter: AdvanceCommonBannerAdapter, price: number) => {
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
    banner_didAdLoadFailed: (adapter: AdvanceCommonBannerAdapter, error: AdvanceError) => {
      let supplier = this.matchSupplier(adapter)
      this.checkTarget(supplier, AdvanceAdnLoadAdState.failed, error)
    },
    banner_didAdShow: (adapter: AdvanceCommonBannerAdapter) => {
      const supplier = this.matchSupplier(adapter)
      if (this.recordAdImpression(supplier)) {
        // 渠道可能在获取视图时同步回调曝光，截帧时读取实际挂载的容器。
        this.startMaterialInspection(supplier, {
          getComponent: () => this.winAdapter === adapter ? this.materialCaptureController?.getCaptureComponent() :
            undefined
        })
      }
      this.reportAdnTask(AdvanceAdnReportTKEventType.exposed, supplier)
      this.mListener?.onAdShow()
    },
    banner_didAdShowFailed: (adapter: AdvanceCommonBannerAdapter, error: AdvanceError) => {
      let supplier = this.matchSupplier(adapter)
      this.reportAdnTask(AdvanceAdnReportTKEventType.failed, supplier, error)
      this.mListener?.onAdShowFailed(error)
      // 销毁各渠道Adapter对象
      this.destroyAdapters()
    },
    banner_didAdClick: (adapter: AdvanceCommonBannerAdapter) => {
      const supplier = this.matchSupplier(adapter)
      this.recordAdClick(supplier)
      this.reportAdnTask(AdvanceAdnReportTKEventType.clicked, supplier)
      this.mListener?.onAdClick()
    },
    banner_didAdClose: () => {
      this.finishMaterialInspection()
      this.materialCaptureController = undefined
      this.mListener?.onAdClose()
      // 销毁各渠道Adapter对象
      this.destroyAdapters()
    }
  }

}
