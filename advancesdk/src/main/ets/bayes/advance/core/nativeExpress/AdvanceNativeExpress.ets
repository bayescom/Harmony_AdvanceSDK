import { AdvanceAdBase } from '../AdvanceAdBase';
import { AdvanceNativeExpressListener } from '../AdvanceAdOpenListener';
import { NodeController } from '@kit.ArkUI';
import { AdvanceCommonNativeExpressAdapter } from '../adn/AdvanceCommonAdapter';
import { AdvanceAdnLoadAdState, AdvanceAdnReportTKEventType } from '../../define/AdvanceDefine';
import { AdvanceAdInfo, AdvanceError, AdvanceAdLoadConfig, BYApp, BYLog } from '../../../../../../../Index';
import { AdvanceCommonNativeExpressAdapterBridge } from '../adn/AdvanceCommonNativeExpressAdapterBridge';
import { AdvanceAdCacheManager } from '../../cache/AdvanceAdCacheManager';
import { AdvanceAdType } from '../../model/AdvanceAdInfo';
import { AdvMaterialCaptureNodeController } from '../../utils/MaterialInspection/AdvMaterialCaptureNodeController';

export class AdvanceNativeExpress extends AdvanceAdBase {
  constructor(option: AdvanceAdLoadConfig) {
    super(option)
    this.adSlotType = AdvanceAdType.nativeExpress
  }

  private mListener?: AdvanceNativeExpressListener
  private materialCaptureController?: AdvMaterialCaptureNodeController

  // 广告策略加载失败
  protected override loadStrategyFailed(err: AdvanceError): void {
    this.mListener?.onAdLoadFailed(err)
    this.destroyAdapters()
  }

  // 加载某一个渠道对象
  protected override loadAnyAdnAdapter(adapter: AdvanceCommonNativeExpressAdapter): void {
    adapter.adapter_setNativeExpressBridge(this.bridge)
    if (adapter.isFromCache) {
      this.bridge.nativeExpress_didAdLoaded(adapter, adapter.price)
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
    const adapter = this.winAdapter as AdvanceCommonNativeExpressAdapter
    const supplier = this.matchSupplier(adapter)
    // 开始渲染前删除缓存，无需等待渲染成功回调。
    AdvanceAdCacheManager.removeAdCacheModelFromCachedKey(supplier.sdk_id, adapter)
    this.scheduleAutoLoadIfNeeded(supplier)
    this.mListener?.onAdLoaded(adInfo)
    // 竞胜的广告源渲染广告
    adapter.adapter_render(BYApp.getUIContext())
  }

  setAdListener(listener: AdvanceNativeExpressListener) {
    this.mListener = listener
  }

  loadAd() {
    this.loadStrategy()
  }

  getAdComponent(): NodeController | undefined {
    const adapter = this.winAdapter as AdvanceCommonNativeExpressAdapter
    const controller = adapter?.adapter_getAdComponent()
    if (!controller) {
      return undefined
    }
    if (this.materialCaptureController?.adController !== controller) {
      this.materialCaptureController = new AdvMaterialCaptureNodeController(controller)
    }
    return this.materialCaptureController
  }

  protected bridge: AdvanceCommonNativeExpressAdapterBridge = {
    nativeExpress_didAdLoaded: (adapter: AdvanceCommonNativeExpressAdapter, price: number) => {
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
    nativeExpress_didAdLoadFailed: (adapter: AdvanceCommonNativeExpressAdapter, error: AdvanceError) => {
      let supplier = this.matchSupplier(adapter)
      this.checkTarget(supplier, AdvanceAdnLoadAdState.failed, error)
    },
    nativeExpress_didAdRenderSuccess: (adapter: AdvanceCommonNativeExpressAdapter) => {
      const frequencyError = this.displayFrequencyError(this.matchSupplier(adapter))
      if (frequencyError) {
        this.bridge.nativeExpress_didAdRenderFail(adapter, frequencyError)
        return
      }
      this.mListener?.onRenderSuccess()
    },
    nativeExpress_didAdRenderFail: (adapter: AdvanceCommonNativeExpressAdapter, error: AdvanceError) => {
      let supplier = this.matchSupplier(adapter)
      this.reportAdnTask(AdvanceAdnReportTKEventType.failed, supplier, error)
      this.mListener?.onRenderFail(error)
      // 销毁各渠道Adapter对象
      this.destroyAdapters()
    },
    nativeExpress_didAdShow: (adapter: AdvanceCommonNativeExpressAdapter) => {
      const supplier = this.matchSupplier(adapter)
      if (this.recordAdImpression(supplier)) {
        // 截帧时再获取挂载的容器，兼容渠道同步回调曝光。
        this.startMaterialInspection(supplier, {
          getComponent: () => this.winAdapter === adapter ? this.materialCaptureController?.getCaptureComponent() :
            undefined
        })
      }
      this.reportAdnTask(AdvanceAdnReportTKEventType.exposed, supplier)
      this.mListener?.onAdShow()
    },
    nativeExpress_didAdClick: (adapter: AdvanceCommonNativeExpressAdapter) => {
      const supplier = this.matchSupplier(adapter)
      this.recordAdClick(supplier)
      this.reportAdnTask(AdvanceAdnReportTKEventType.clicked, supplier)
      this.mListener?.onAdClick()
    },
    nativeExpress_didAdClose: (adapter: AdvanceCommonNativeExpressAdapter) => {
      this.finishMaterialInspection()
      this.materialCaptureController = undefined
      this.mListener?.onAdClose()
      // 销毁各渠道Adapter对象
      this.destroyAdapters()
    },
    nativeExpress_didAdVideoPlayStart: (adapter: AdvanceCommonNativeExpressAdapter) => {
      if (this.mListener?.onVideoPlayStart) {
        this.mListener?.onVideoPlayStart()
      }
    },
    nativeExpress_didAdVideoPlayEnd: (adapter: AdvanceCommonNativeExpressAdapter) => {
      if (this.mListener?.onVideoPlayEnd) {
        this.mListener?.onVideoPlayEnd()
      }
    },
    nativeExpress_didAdVideoPlayFailed: (adapter: AdvanceCommonNativeExpressAdapter, error: AdvanceError) => {
      if (this.mListener?.onVideoPlayFailed) {
        this.mListener?.onVideoPlayFailed(error)
      }
    }
  }
}
