import { BYStrUtil } from '../../basic/util/BYStrUtil';
import { systemDateTime } from '@kit.BasicServicesKit';
import { BYLog } from '../../basic/BYLog';
import { AdvanceAdLoadConfig } from '../config/AdvanceAdConfig';
import { AdvanceServerReward, AdvanceSupplierModel } from '../model/AdvanceNetModel';
import { AdvanceAdInfo, AdvanceAdType } from '../model/AdvanceAdInfo';
import { AdvanceError } from '../define/AdvanceError';
import { AdvanceAdnReportTKEventType } from '../define/AdvanceDefine';
import AdvanceNetwork from '../net/AdvanceNetwork';
import { AdvanceADNUnitData } from './adn/AdvanceCommonAdapter';

export class AdvanceUtil {
  static getAdvanceAdInfo(supplier: AdvanceSupplierModel, fromCache: boolean): AdvanceAdInfo {
    let result = new AdvanceAdInfo()
    if (supplier) {
      result.adnID = supplier.id
      result.adnName = supplier.name
      result.appID = supplier.mediaid
      result.adSlotID = supplier.adspotid
      result.biddingType = supplier.is_head_bidding
      result.price = supplier.sdk_price
      result.fromCache = fromCache
    }
    return result
  }

  // tk上报拼接参数
  static joinUrlParameters(url: string, eventType: AdvanceAdnReportTKEventType, price: number,
    loadTimeStamp: number, cacheReqId?: string, error?: AdvanceError): string {
    // replace timestamp
    let currentTimeStamp = systemDateTime.getTime()
    url = BYStrUtil.replaceAll(url, "__TIME__", `${currentTimeStamp}`)
    /// append is_cached & cached_reqid
    if (BYStrUtil.isNotEmpty(cacheReqId)) {
      url += `&is_cached=1&cached_reqid=${cacheReqId}`
    }
    let costTime = currentTimeStamp - loadTimeStamp
    switch (eventType) {
      case AdvanceAdnReportTKEventType.loaded:
      case AdvanceAdnReportTKEventType.loadend:
        // 拼接SDK启动耗时
        url += `&t_msg=l_${costTime}`
        break
      case AdvanceAdnReportTKEventType.succeed:
        // 拼接竞价
        if (price) {
          url += `&bidResult=${price}`
        }
        break
      case AdvanceAdnReportTKEventType.exposed:
      case AdvanceAdnReportTKEventType.bidWin:
        // 拼接广告曝光/竞价成功耗时
        url += `&t_msg=tt_${costTime}`
        // 拼接竞价
        if (price) {
          url += `&bidResult=${price}`
        }
        break
      case AdvanceAdnReportTKEventType.failed:
        // 拼接错误码
        if (error) {
          url += `&t_msg=err_${error.code}`
        }
        break
      default:
        break
    }
    return url
  }
}

/** 普通加载和自动加载共用的渠道参数与 TK 上报。 */
export class AdvanceAdnUtil {
  private static readonly submittedEvents: WeakMap<AdvanceSupplierModel, Set<AdvanceAdnReportTKEventType>> =
    new WeakMap()

  /** 按广告位配置和策略渠道信息构造 Adapter 加载参数。 */
  static createAdnUnitData(supplier: AdvanceSupplierModel, adConfig: AdvanceAdLoadConfig,
    adType: AdvanceAdType, serverReward?: AdvanceServerReward): AdvanceADNUnitData {
    const unitData = new AdvanceADNUnitData()
    unitData.adnId = supplier.id
    unitData.placementId = supplier.adspotid
    unitData.timeout = supplier.timeout
    unitData.adType = adType
    //宽高属性值设置
    unitData.vpWidth = adConfig.adWidth ?? 0
    unitData.vpHeight = adConfig.adHeight ?? 0
    //激励相关设置
    unitData.rewardVideoModel = adConfig.rewardVideoModel
    unitData.serverRewardName = serverReward?.name
    unitData.serverRewardCount = serverReward?.count
    //自定义ADN扩展信息
    if (supplier.custom_params) {
      unitData.custom_adn_extra = JSON.parse(supplier.custom_params)
    }
    return unitData
  }

  /** 同一渠道实例的同类事件只提交一轮 TK 上报。 */
  static reportAdnEvent(eventType: AdvanceAdnReportTKEventType, supplier: AdvanceSupplierModel,
    loadTimestamp: number, error?: AdvanceError): void {
    let reportUrls: string[]
    switch (eventType) {
      case AdvanceAdnReportTKEventType.loaded:
        reportUrls = supplier.loadedtk
        break
      case AdvanceAdnReportTKEventType.loadend:
        reportUrls = supplier.loadendtk
        break
      case AdvanceAdnReportTKEventType.succeed:
        reportUrls = supplier.succeedtk
        break
      case AdvanceAdnReportTKEventType.failed:
        reportUrls = supplier.failedtk
        break
      case AdvanceAdnReportTKEventType.exposed:
        reportUrls = supplier.imptk
        break
      case AdvanceAdnReportTKEventType.clicked:
        reportUrls = supplier.clicktk
        break
      case AdvanceAdnReportTKEventType.bidWin:
        reportUrls = supplier.wintk
        break
      default:
        return
    }
    if (!reportUrls?.length) {
      return
    }
    const events = AdvanceAdnUtil.submittedEvents.get(supplier) ?? new Set<AdvanceAdnReportTKEventType>()
    if (events.has(eventType)) {
      return
    }
    events.add(eventType)
    AdvanceAdnUtil.submittedEvents.set(supplier, events)

    reportUrls.forEach(async (url: string) => {
      const reportUrl = AdvanceUtil.joinUrlParameters(url, eventType, supplier.sdk_price, loadTimestamp,
        supplier.cachedReqId, error)
      const success = await AdvanceNetwork.shared().reportUrl(reportUrl)
      BYLog.debug(`AdvanceTK上报${success ? '成功' : '失败'}：${reportUrl}`)
    })
  }
}
