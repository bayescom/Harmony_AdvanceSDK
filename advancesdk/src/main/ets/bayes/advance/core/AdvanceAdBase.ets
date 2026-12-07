import { BYLog } from '../../basic/BYLog'
import { AdvanceAdLoadConfig } from '../config/AdvanceAdConfig'
import { AdvanceSetting } from '../config/AdvanceSetting'
import { AdvanceConstant } from '../define/AdvanceConstant'
import {
  AdvanceError,
  ADV_ERR_ALL_ADN_FAILED,
  ADV_ERR_DATA_NULL,
  ADV_ERR_ADN_TIMEOUT,
  ADV_ERR_CUSTOM_ADN_LOAD_FAILED
} from '../define/AdvanceError'
import { AdvanceStrategyModel, AdvanceSupplierModel } from '../model/AdvanceNetModel'
import { AdvanceStrategyRequest } from '../net/AdvanceStrategyRequest'
import { AdvanceCommonAdapter } from './adn/AdvanceCommonAdapter'
import AdvanceNetwork from '../net/AdvanceNetwork'
import { AdvanceAdnUtil, AdvanceUtil } from './AdvanceUtil'
import {
  AdvanceAdnLoadAdState, AdvanceAdnReportTKEventType,
} from '../define/AdvanceDefine'
import { AdvanceAdInfo, AdvanceAdType,
  AdvBidWinLossResult,
  AdvBidWinLossResultType,
  AdvRewardCallbackInfo, AdvRewardVideoModel } from '../model/AdvanceAdInfo'
import { AdvanceADNManager } from './adn/AdvanceADNManager'
import { systemDateTime } from '@kit.BasicServicesKit'
import { window } from '@kit.ArkUI'
import { BYUtil } from '../../basic/BYUtil'
import { AdvanceAdCacheManager } from '../cache/AdvanceAdCacheManager'
import { AdvConfigCacheManager } from '../cache/AdvConfigCacheManager'
import { AdvFrequencyControlManager } from '../utils/AdvFrequencyControlManager'
import { AdvMaterialCaptureManager, AdvMaterialCaptureStatus,
  AdvMaterialCaptureTarget } from '../utils/MaterialInspection/AdvMaterialCaptureManager'
import { AdvAutoLoadManager } from './autoLoad/AdvAutoLoadManager'


const TAG = `[AdvanceAdBase] `

export abstract class AdvanceAdBase {
  protected adConfig: AdvanceAdLoadConfig
  protected adSlotType: AdvanceAdType = AdvanceAdType.unknown
  protected winAdapter?: AdvanceCommonAdapter
  private adapterMap: Map<string, AdvanceCommonAdapter> | undefined = new Map()
  private strategyModel = new AdvanceStrategyModel()
  private errorInfo = new Map<string, object>()
  private currentRequestId: string = '' // 本次广告请求 ID
  private isImpressionCounted: boolean = false
  protected materialCaptureWindowStage?: window.WindowStage
  private materialCaptureManager?: AdvMaterialCaptureManager
  private isClickCounted: boolean = false
  private didScheduleAutoLoad: boolean = false
  private loadTimestamp: number = 0 // 发起请求时间戳
  private timeoutId: number = 0
  // 已根据优先级排序的第一组parallel渠道
  private parallelSuppliers: AdvanceSupplierModel[] = []
  // head_bidding组渠道
  private biddingSuppliers: AdvanceSupplierModel[] = []
  // 所有参与并发的渠道
  private allSuppliers: AdvanceSupplierModel[] = []
  // 混合策略组渠道
  private mixedSuppliers: AdvanceSupplierModel[] = []
  // bidding组中最高价渠道
  private bidTargetSupplier?: AdvanceSupplierModel

  // abstract functions
  // abstract loadStrategySuccess(model: AdvanceStrategyModel)
  protected abstract loadStrategyFailed(err: AdvanceError)

  // abstract startBidding(suppliers: AdvanceSupplierModel[])
  protected abstract loadAnyAdnAdapter(adapter: AdvanceCommonAdapter)

  protected abstract allAdnLoadAdFailed(err: AdvanceError)

  protected abstract adnBidWin(adInfo: AdvanceAdInfo)

  protected constructor(config: AdvanceAdLoadConfig) {
    this.adConfig = config
    this.adConfig.reqId = BYUtil.getReqID()
  }

  protected loadStrategy(): void {
    const placementId = this.adConfig.placementId
    // 缓存策略和实时刷新共用一次广告位请求额度。
    const frequencyError = AdvFrequencyControlManager.consumeRequestQuotaForAdspotId(placementId)
    if (frequencyError) {
      this.loadStrategyFailed(frequencyError)
      return
    }

    this.currentRequestId = this.adConfig.reqId ?? BYUtil.getReqID()
    this.loadTimestamp = systemDateTime.getTime()
    const cachedStrategy = AdvConfigCacheManager.strategyForAdspot(placementId)

    if (cachedStrategy) {
      this.startStrategyWithModel(cachedStrategy)
    }

    // 每次都请求最新策略；已命中缓存时，响应只用于更新下次请求的缓存。
    AdvanceStrategyRequest.requestAdStrategy(this.adConfig, (error, strategy) => {
      if (error || !strategy) {
        if (!cachedStrategy) {
          const failure = error ?? new AdvanceError(ADV_ERR_DATA_NULL, '获取到的策略信息为空')
          this.loadStrategyFailed(failure)
        }
        return
      }

      // 仅在服务端允许缓存时，将最新策略同步写入磁盘。
      if (strategy.setting.enable_strategy_cache === 1) {
        AdvConfigCacheManager.cacheStrategy(placementId, strategy)
      }
      if (!cachedStrategy) {
        this.startStrategyWithModel(strategy)
      }
    })

  }

  /** 加载完成后复核渠道展示额度，受限渠道沿用原有加载失败路径。 */
  protected checkAdnLoadFrequency(supplier: AdvanceSupplierModel): boolean {
    const frequencyError = AdvFrequencyControlManager.canDisplayAdForSupplier(supplier)
    if (frequencyError && supplier.loadAdState === AdvanceAdnLoadAdState.ready) {
      this.checkTarget(supplier, AdvanceAdnLoadAdState.failed, frequencyError)
    }
    return frequencyError === undefined
  }

  /** 展示前依次校验广告位和渠道的曝光、点击上限。 */
  protected displayFrequencyError(supplier: AdvanceSupplierModel): AdvanceError | undefined {
    return AdvFrequencyControlManager.canDisplayAdForAdspotId(this.adConfig.placementId) ??
      AdvFrequencyControlManager.canDisplayAdForSupplier(supplier)
  }

  protected recordAdImpression(supplier: AdvanceSupplierModel): boolean {
    if (this.isImpressionCounted) {
      return false
    }
    this.isImpressionCounted = true
    AdvFrequencyControlManager.recordValidImpressionForAdspotId(this.adConfig.placementId)
    AdvFrequencyControlManager.recordValidImpressionForSupplier(supplier)
    return true
  }

  protected recordAdClick(supplier: AdvanceSupplierModel): void {
    if (!this.isClickCounted) {
      this.isClickCounted = true
      AdvFrequencyControlManager.recordClickForAdspotId(this.adConfig.placementId)
      AdvFrequencyControlManager.recordClickForSupplier(supplier)
    }
  }

  /** 每个广告对象只为消费的渠道安排一次自动加载。 */
  protected scheduleAutoLoadIfNeeded(supplier: AdvanceSupplierModel): void {
    if (this.didScheduleAutoLoad || !supplier.enable_cache) {
      return
    }
    this.didScheduleAutoLoad = true
    AdvAutoLoadManager.schedulePreload(this.adConfig, supplier, this.adSlotType)
  }

  // 缓存和实时策略共用执行入口。
  private startStrategyWithModel(strategy: AdvanceStrategyModel): void {
    this.strategyModel = strategy
    this.loadSuppliersConcurrently()
  }

  // 并发加载各个渠道SDK
  private loadSuppliersConcurrently() {
    if (this.strategyModel.setting.head_bidding_group.length == 0 && !this.bidTargetSupplier) { // 瀑布流模式，无head_bidding渠道
      // 策略组无数据说明所有的组加载广告全部没有成功（因为第一层执行完总会被remove掉）
      if (this.strategyModel.setting.parallel_group.length == 0) {
        // Adn竞败通知
        this.allSuppliers.forEach((supplier: AdvanceSupplierModel) => {
          this.adapterMap?.get(supplier.sdk_id)?.adapter_sendNotification({bidResultType: AdvBidWinLossResultType.loss, winPrice: 0, secondPrice: 0})
        })
        this.allAdnLoadAdFailed(new AdvanceError(ADV_ERR_ALL_ADN_FAILED,
          `所有平台都未返回广告（失败或超时）\n详情：${JSON.stringify(Array.from(this.errorInfo))}`))
        return
      }
    }
    // 取BiddingGroup组
    if (this.strategyModel.setting.head_bidding_group.length) {
      this.biddingSuppliers = this.strategyModel.setting.head_bidding_group.map((priority: number) => {
        return this.strategyModel.suppliers.filter((supplier: AdvanceSupplierModel) => {
          return supplier.priority === priority
        })[0]
      })
    }
    // 取parallelGroup当前第一层策略组
    if (this.strategyModel.setting.parallel_group.length) {
      this.parallelSuppliers = this.strategyModel.setting.parallel_group[0].map((priority: number) => {
        return this.strategyModel.suppliers.filter((supplier: AdvanceSupplierModel) => {
          return supplier.priority === priority
        })[0]
      })
    }
    // 对parallelSuppliers进行排序
    if (this.parallelSuppliers.length > 1) {
      this.sortedForPriceWithSuppliers(this.parallelSuppliers)
    }

    // 合并2个组，开始执行竞价策略的回调
    let templeSuppliers = new Array<AdvanceSupplierModel>()
    if (this.biddingSuppliers.length) {
      templeSuppliers.push(...this.biddingSuppliers)
    }
    if (this.parallelSuppliers.length) {
      templeSuppliers.push(...this.parallelSuppliers)
    }
    // this.startBidding(templeSuppliers)
    // 并发执行混合策略下队列中的广告请求
    templeSuppliers.forEach(async (supplier: AdvanceSupplierModel) => {
      // 这样写防止丢失parallelGroup第二组的渠道
      this.allSuppliers.push(supplier)
      this.reportAdnTask(AdvanceAdnReportTKEventType.loaded, supplier)

      const adnData = AdvanceAdnUtil.createAdnUnitData(supplier, this.adConfig, this.adSlotType,
        this.strategyModel.server_reward)
      // 初始化SDK
      let error = await AdvanceADNManager.loadADN(supplier)
      // 初始化可能晚于渠道超时，已结束的渠道不能再绑定缓存 Adapter 的 Bridge。
      if (supplier.loadAdState !== AdvanceAdnLoadAdState.ready) {
        return
      }
      if (error) {
        BYLog.debug(`${supplier.name}渠道SDK执行初始化失败`)
        this.checkTarget(supplier, AdvanceAdnLoadAdState.failed, error)
        return // 在 forEach 中相当于 continue
      }
      BYLog.debug(`${supplier.name}渠道SDK执行初始化成功`)
      this.reportAdnTask(AdvanceAdnReportTKEventType.loadend, supplier)

      let adapter: AdvanceCommonAdapter | undefined = undefined
      // 尝试获取Adapter缓存
      const cacheModel = supplier.enable_cache
        ? AdvanceAdCacheManager.getAdCacheModelFromCachedKey(supplier.sdk_id) : undefined
      const frequencyError = AdvFrequencyControlManager.consumeRequestQuotaForSupplier(supplier, cacheModel !== undefined)
      if (frequencyError) {
        this.checkTarget(supplier, AdvanceAdnLoadAdState.failed, frequencyError)
        return
      }
      if (supplier.enable_cache && cacheModel) {
        // 此次加载允许缓存 且 内存中存在Adapter缓存时
        supplier.cachedReqId = cacheModel.sourceReqId; //用于tk上报
        adapter = cacheModel.adObject as AdvanceCommonAdapter
        adapter.unitData = adnData
        adapter.isFromCache = true
        adapter.price = cacheModel.price
      } else {
        // 即时生成用来加载广告adn的适配器，进行后续广告请求及展示操作
        adapter = await AdvanceADNManager.generateAdnAdapter(adnData)
        if (!adapter) {// 开发者自定义adapter类不存在
          this.checkTarget(supplier, AdvanceAdnLoadAdState.failed, new AdvanceError(ADV_ERR_CUSTOM_ADN_LOAD_FAILED, `自定义Adn配置类获取失败【请检查配置类是否在模块的Index文件中被导出】`))
          return
        }
      }
      // 添加元素
      if (adapter) {
        this.adapterMap?.set(supplier.sdk_id, adapter)
        this.loadAnyAdnAdapter(adapter)
      }
    })

    // 执行完后移除parallel组渠道，确保再次调用此函数时能获取到下一组渠道
    if (this.strategyModel.setting.parallel_group.length) {
      this.strategyModel.setting.parallel_group.shift();
    }
    // 执行完后移除bidding组渠道，确保再次调用此函数时该组不再参与竞价
    if (this.strategyModel.setting.head_bidding_group.length) {
      [this.strategyModel.setting.head_bidding_group.splice(0)]
    }
    this.timeoutId = setTimeout(() => {
      this.observeLoadAdTimeout()
    }, this.strategyModel.setting.parallel_timeout)

  }

  // 超时监测
  private observeLoadAdTimeout() {
    let timeoutParallelSuppliers = this.parallelSuppliers.filter((supplier: AdvanceSupplierModel) => {
      return supplier.loadAdState === AdvanceAdnLoadAdState.ready || supplier.loadAdState === undefined
    })
    // check方法中对parallelSuppliers进行了移除操作，所以创建超时数组避免边遍历边移除带来问题
    timeoutParallelSuppliers.forEach((supplier: AdvanceSupplierModel, index: number) => {
      this.checkTarget(supplier, AdvanceAdnLoadAdState.timeout,
        new AdvanceError(ADV_ERR_ADN_TIMEOUT, '渠道广告加载超时'))
    })
    let timeoutBiddingSuppliers = this.biddingSuppliers.filter((supplier: AdvanceSupplierModel) => {
      return supplier.loadAdState === AdvanceAdnLoadAdState.ready || supplier.loadAdState === undefined
    })
    timeoutBiddingSuppliers.forEach((supplier: AdvanceSupplierModel, index: number) => {
      this.checkTarget(supplier, AdvanceAdnLoadAdState.timeout,
        new AdvanceError(ADV_ERR_ADN_TIMEOUT, '渠道广告加载超时'))
    })
  }

  /**
   * 检测是否命中用于展示的渠道
   * 由每个渠道SDK Callback返回结果时调用 或 超时后调用 或 SDK初始化失败时调用
   * @param supplier: loadAd后返回结果的某个渠道
   * @param state: loadAd后返回结果状态
   * @param error: 错误信息
   */
  protected checkTarget(supplier: AdvanceSupplierModel, state: AdvanceAdnLoadAdState, error?: AdvanceError) {
    // 监测超时的回调中已经执行了本方法，所以超时后渠道再返回的数据直接丢弃
    if (supplier.loadAdState == AdvanceAdnLoadAdState.timeout) {
      return;
    }
    supplier.loadAdState = state
    switch (state) {
      case AdvanceAdnLoadAdState.success:
        // 上报渠道广告获取成功
        this.reportAdnTask(AdvanceAdnReportTKEventType.succeed, supplier)
        break
      case AdvanceAdnLoadAdState.failed:
      case AdvanceAdnLoadAdState.timeout:
        // 移除失败和超时的渠道
        if (!supplier.is_head_bidding) {
          this.parallelSuppliers.splice(this.parallelSuppliers.indexOf(supplier), 1)
        } else {
          this.biddingSuppliers.splice(this.biddingSuppliers.indexOf(supplier), 1)
        }
        // 上报渠道广告获取失败/超时/初始化失败
        this.reportAdnTask(AdvanceAdnReportTKEventType.failed, supplier, error)
        break
      default:
        break
    }

    // biddingSuppliers元素为空 有2种可能
    // 1：本身无headbidding渠道，即瀑布流策略
    // 2：本身有headbidding渠道，但是组内渠道都执行失败了，此时也走瀑布流策略
    if (this.biddingSuppliers.length === 0 && !this.bidTargetSupplier) {
      // 进入瀑布流竞价执行、选中流程
      this.enterWaterfallFlow();

    } else { // 混合竞价模式（瀑布流 + 头部竞价）

      // 检测bidding组是否全部返回了结果，失败或超时渠道此前已被删除
      if (this.biddingSuppliers.filter((supplier: AdvanceSupplierModel) => {
        return supplier.loadAdState === AdvanceAdnLoadAdState.ready || supplier.loadAdState === undefined
      }).length) {
        return;
      }

      // 此时bidding组全部返回了结果，且组内都是竞价成功的渠道
      if (!this.bidTargetSupplier && this.biddingSuppliers.length) {
        // 对biddingSuppliers进行排序
        this.sortedForPriceWithSuppliers(this.biddingSuppliers)
        // 取出最高价渠道
        this.bidTargetSupplier = this.biddingSuppliers[0]
      }

      // 进入混合竞价（瀑布流 + 头部竞价）执行、选中流程
      this.enterWaterfallMixedHeadbiddingFlow()
    }
  }

  // 进入瀑布流竞价执行、选中流程
  private enterWaterfallFlow() {
    // 该parallel组渠道广告均返回失败，执行下一组渠道并发
    if (this.parallelSuppliers.length == 0) {
      clearTimeout(this.timeoutId)
      this.loadSuppliersConcurrently()
      return;
    }
    /// 命中用于展示的渠道并回调
    this.hitTheTargetWithSuppliers(this.parallelSuppliers)
  }

  // 进入混合竞价（瀑布流 + 头部竞价）执行、选中流程
  private enterWaterfallMixedHeadbiddingFlow() {
    // 如果当前的parallelSuppliers都返回失败，并且bidTarget 比下一组的最高价低 则需要开启下一组parallelGroup
    if (this.parallelSuppliers.length === 0 && this.strategyModel.setting.parallel_group.length) {
      let nextGroupPriorities = this.strategyModel.setting.parallel_group[0]
      let nextGroupSuppliers = nextGroupPriorities.map((priority: number) => {
        return this.strategyModel.suppliers.filter((supplier: AdvanceSupplierModel) => {
          return supplier.priority === priority
        })[0]
      })
      this.sortedForPriceWithSuppliers(nextGroupSuppliers)
      if (nextGroupSuppliers.length && this.bidTargetSupplier &&
        this.bidTargetSupplier.sdk_price < nextGroupSuppliers[0].sdk_price) {
        clearTimeout(this.timeoutId)
        this.loadSuppliersConcurrently()
        return;
      }
    }

    // 无需开启下一组parallelGroup时，直接产生最新的执行队列
    this.mixedSuppliers = new Array<AdvanceSupplierModel>()
    if (this.bidTargetSupplier) {
      this.mixedSuppliers.push(this.bidTargetSupplier)
    }
    if (this.parallelSuppliers.length) {
      this.mixedSuppliers.push(...this.parallelSuppliers)
    }
    // 对最新产生的执行队列按价格进行排序
    this.sortedForPriceWithSuppliers(this.mixedSuppliers)
    // 命中用于展示的渠道并回调
    this.hitTheTargetWithSuppliers(this.mixedSuppliers)

  }

  // 命中用于展示的渠道并回调
  private hitTheTargetWithSuppliers(suppliers: AdvanceSupplierModel[]) {
    let target = suppliers[0]
    if (target.loadAdState === AdvanceAdnLoadAdState.success && !target.isHit) {
      clearTimeout(this.timeoutId)
      target.isHit = true
      this.winAdapter = this.adapterMap?.get(target.sdk_id)
      this.adnBidWin(AdvanceUtil.getAdvanceAdInfo(target, this.winAdapter?.isFromCache ?? false))
      // Adn竞胜通知
      let secondPrice = 0
      if (suppliers.length > 1) {
        secondPrice = suppliers[1].sdk_price
      }
      this.winAdapter?.adapter_sendNotification({bidResultType: AdvBidWinLossResultType.win, winPrice: target.sdk_price, secondPrice: secondPrice})
      // 竞胜上报
      this.reportAdnTask(AdvanceAdnReportTKEventType.bidWin, target)

      // Adn竞败通知
      const bidResult: AdvBidWinLossResult = {bidResultType: AdvBidWinLossResultType.loss, winPrice: target.sdk_price, secondPrice: 0}
      this.allSuppliers.filter((supplier: AdvanceSupplierModel) => {
        return supplier !== target
      }).forEach((supplier: AdvanceSupplierModel) => {
        this.adapterMap?.get(supplier.sdk_id)?.adapter_sendNotification(bidResult)
      })
    }
  }

  // 混合策略排序规则：1. 按价格排序 2. 价格一样按优先级排序
  private sortedForPriceWithSuppliers(suppliers: AdvanceSupplierModel[]) {
    suppliers.sort((a: AdvanceSupplierModel, b: AdvanceSupplierModel) => {
      if (a.sdk_price == b.sdk_price) {
        return a.priority - b.priority
      }
      return b.sdk_price - a.sdk_price
    })
  }

  // 设置渠道返回的竞价
  protected setECPMIfNeeded(supplier: AdvanceSupplierModel, ecpm: number) {
    if (supplier.is_head_bidding && ecpm > 0) {
      supplier.sdk_price = ecpm
    }
  }

  // 根据 adapter 匹配 supplier 对象
  protected matchSupplier(adapter: AdvanceCommonAdapter): AdvanceSupplierModel {
    // 步骤1：在 adapterMap 中找到匹配的 key
    let foundKey: string | undefined;
    this.adapterMap?.forEach((value, key) => {
      if (value === adapter) {
        foundKey = key;
      }
    });
    // 步骤2：在 suppliers 数组中查找匹配的对象
    if (foundKey) {
      return this.allSuppliers.filter((supplier: AdvanceSupplierModel) => {
        return supplier.sdk_id === foundKey;
      })[0]; // 返回第一个匹配项
    }
    return new AdvanceSupplierModel();
  }

  // 销毁各渠道Adapter对象
  protected destroyAdapters(): void {
    /**
     * 将一个对象变量赋值为 null 或 undefined 不会立刻让该对象在内存中被销毁，而是解除了该变量对对象的引用。
     * 真正的销毁（内存释放）是由底层的 GC（Garbage Collection，垃圾回收器） 自动完成的。
     * 所以，此处跟 OC 不同，不要置空adapterMap，否则会对后续逻辑产生影响
     */
    // this.adapterMap = undefined
  }

  /**
   * TK监测数据上报
   * @param eventType 事件类型
   * @param supplier 渠道对象
   * @param error 错误信息
   */
  protected reportAdnTask(eventType: AdvanceAdnReportTKEventType, supplier: AdvanceSupplierModel,
    error?: AdvanceError) {
    if (error) {
      this.collectAdnError(supplier, error)
    }
    AdvanceAdnUtil.reportAdnEvent(eventType, supplier, this.loadTimestamp, error)
  }

  // 收集渠道广告加载错误的信息
  private collectAdnError(supplier: AdvanceSupplierModel, error?: AdvanceError) {
    // key: 渠道名-渠道id-sdk_id
    if (error) {
      const key = `${supplier.name}-${supplier.id}-${supplier.sdk_id}`
      this.errorInfo.set(key, error)
    }
  }

  // 验证激励回调
  protected verifyRewardVideo(
    rewardVideoModel: AdvRewardVideoModel | undefined,
    supplier: AdvanceSupplierModel,
    placementId: string,
    completion: (rewardInfo?: AdvRewardCallbackInfo, error?: AdvanceError) => void) {

    let rewardAmount = rewardVideoModel?.rewardAmount ?? (this.strategyModel.server_reward?.count ?? 0)
    let rewardName = rewardVideoModel?.rewardName ?? (this.strategyModel.server_reward?.name ?? "")
    let rewardInfo: AdvRewardCallbackInfo = {sourceId: supplier.id, rewardName: rewardName, rewardAmount: rewardAmount}

    if (this.strategyModel.server_reward?.url) { // 服务端回调验证
      const param: Record<string, string | number> = {
        "timestamp": systemDateTime.getTime(),
        "user_id": rewardVideoModel?.userId ?? "",
        "extra": rewardVideoModel?.extra ?? "",
        "reward_amount": rewardAmount,
        "reward_name": rewardName,
        "trans_id": this.currentRequestId,
        "placement_id": placementId,
        "adn_channel_id": supplier.id,
        "adn_adspot_id": supplier.adspotid,
        "is_cached": supplier.cachedReqId ? 1 : 0,
        "cached_reqid": supplier.cachedReqId ?? ""
      }
      AdvanceNetwork.shared().verifyServerSideRewardedURL(this.strategyModel.server_reward.url, param).then((obj: ESObject) => {
        if (obj.code == 1) {
          completion(rewardInfo, undefined)
        } else {
          completion(undefined, new AdvanceError(obj.code, obj.msg))
        }
      })
    } else { // 客户端回调
      completion(rewardInfo, undefined)
    }
  }

  /** 首次曝光时启动采样，图片上传成功后上报巡检信息。 */
  protected async startMaterialInspection(supplier: AdvanceSupplierModel,
    componentTarget?: AdvMaterialCaptureTarget): Promise<void> {
    const stage = this.materialCaptureWindowStage
    if ((!stage && !componentTarget) || !supplier.sdk_id) {
      return
    }

    const exposureTime = systemDateTime.getTime()
    const requestId = this.currentRequestId
    const capture = new AdvMaterialCaptureManager()
    try {
      const config = AdvConfigCacheManager.materialInspectionConfig()
      if (config?.enable !== 1) {
        return
      }
      this.materialCaptureManager = capture
      let target = componentTarget
      if (!target && stage) {
        const mainWindow = stage.getMainWindowSync()
        const context = mainWindow.getUIContext().getHostContext()
        // 渠道可能使用子窗口展示广告，曝光时确定具体的采样窗口。
        const captureWindow = context ? await window.getLastWindow(context) : mainWindow
        target = { window: captureWindow }
      }
      if (!target || this.materialCaptureManager !== capture) {
        return
      }
      const result = await capture.startCaptureIfNeeded(target, supplier.sdk_id)
      if (result.status !== AdvMaterialCaptureStatus.uploaded || !result.sampleId) {
        return
      }
      const error = await this.reportMaterialInspection(supplier, result.sampleId, result.urls, exposureTime, requestId)
      if (error) {
        BYLog.error(TAG + '素材巡检上报失败 ' + error.toString())
      }
    } catch (error) {
      BYLog.printE(error)
    } finally {
      if (this.materialCaptureManager === capture) {
        this.materialCaptureManager = undefined
      }
    }
  }

  /** 广告结束后停止后续截帧。组件仍会处理和上传已采到的帧。 */
  protected finishMaterialInspection(): void {
    this.materialCaptureManager?.finishCapture()
    this.materialCaptureManager = undefined
    this.materialCaptureWindowStage = undefined
  }

  /**
   * 上报素材巡检信息。
   * @param supplier 产生曝光的渠道
   * @param sampleId 巡检样本 ID
   * @param imageUrls 图片上传成功后返回的 URL
   * @param exposureTime 曝光的毫秒时间戳
   * @param requestId 曝光时对应的广告请求 ID
   * @returns 成功时返回 undefined，失败时返回 AdvanceError。
   */
  protected async reportMaterialInspection(supplier: AdvanceSupplierModel, sampleId: string, imageUrls: string[],
    exposureTime: number, requestId: string = this.currentRequestId): Promise<AdvanceError | undefined> {
    const parameters: Record<string, string | number | string[]> = {
      'appid': AdvanceSetting.get().appId,
      'sdk_version': AdvanceConstant.ADV_SDK_VERSION_NAME,
      'placement_id': this.adConfig.placementId,
      'adn_channel_id': supplier.id,
      'adn_source_id': supplier.sdk_id,
      'adn_adspot_id': supplier.adspotid,
      'request_id': requestId,
      'cached_reqid': supplier.cachedReqId ?? '',
      'sample_id': sampleId,
      'exposure_timestamp': exposureTime,
      'image_urls': imageUrls
    }
    try {
      const obj: ESObject = await AdvanceNetwork.shared().reportMaterialInspection(parameters)
      if (obj.code == 1) {
        return undefined
      }
      return new AdvanceError(obj.code, obj.msg)
    } catch (error) {
      return error as AdvanceError
    }
  }
}

// 子线程中获取不到打印日志？？？
// @Concurrent
// function global_requestAdnEventTasks(urls: string[], eventType: AdvanceAdnReportTKEventType, price: number,
//   loadTimeStamp: number, cacheReqId?: string, error?: AdvanceError) {
//   urls.forEach(async (url: string) => {
//     let reportUrl = AdvanceUtil.joinUrlParameters(url, eventType, price, loadTimeStamp, cacheReqId, error)
//     let model = await AdvanceNetwork.shared().reportUrl(reportUrl) as AdvanceStrategyModel
//     if (model.code === 200) {
//       BYLog.debug(`AdvanceTK上报成功：${reportUrl}`)
//     } else {
//       BYLog.debug(`AdvanceTK上报失败：${reportUrl}`)
//     }
//   })
// }
