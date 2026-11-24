import { systemDateTime } from '@kit.BasicServicesKit'
import { BYLog } from '../../basic/BYLog'
import { BYPreferencesUtil } from '../../basic/cache/BYPreferencesUtil'
import { AdvConfigCacheManager, AdvanceAdspotConfig } from '../cache/AdvConfigCacheManager'
import { AdvanceSetting } from '../config/AdvanceSetting'
import {
  AdvanceError,
  ADV_ERR_REQUEST_DAILY_LIMIT,
  ADV_ERR_REQUEST_INTERVAL_LIMIT,
  ADV_ERR_IMPRESSION_DAILY_LIMIT,
  ADV_ERR_CLICK_DAILY_LIMIT,
  ADV_ERR_SUPPLIER_REQUEST_DAILY_LIMIT,
  ADV_ERR_SUPPLIER_REQUEST_INTERVAL_LIMIT,
  ADV_ERR_SUPPLIER_IMPRESSION_DAILY_LIMIT,
  ADV_ERR_SUPPLIER_CLICK_DAILY_LIMIT
} from '../define/AdvanceError'
import { AdvanceSupplierModel, AdvanceSupplierRequestLimit } from '../model/AdvanceNetModel'

interface AdvFrequencyRecord {
  dayIdentifier: string
  requestCount: number
  impressionCount: number
  clickCount: number
  lastRequestTimestamp: number
}

const FrequencyPreferenceName = 'AdvFrequencyControl'
const AdspotRecordKeyPrefix = 'AdvFrequencyControlRecordKey'
const SupplierRecordKeyPrefix = 'AdvSupplierFrequencyControlRecordKey'

/** 负责广告位和渠道请求、曝光、点击的本地频控。 */
export class AdvFrequencyControlManager {
  /**
   * 在聚合策略加载前校验曝光、点击、请求次数及间隔，通过后提交请求次数和时间。
   * 缓存策略与实时更新合计一次，加载失败或超时也计一次。未下发配置时仍记录请求。
   * @param adspotId 聚合广告位 ID。
   * @returns 通过时返回 undefined，触发频控时返回 AdvanceError。
   */
  static consumeRequestQuotaForAdspotId(adspotId: string): AdvanceError | undefined {
    return AdvFrequencyControlManager.consumeAdspotRequest(adspotId)
  }

  /**
   * 预加载只校验并消费广告位每日请求次数，保留最近一次普通请求时间。
   * 未下发配置时仍记录请求次数。
   * @param adspotId 聚合广告位 ID。
   * @returns 通过时返回 undefined，达到日请求上限时返回 AdvanceError。
   */
  static consumePreloadRequestCountForAdspotId(adspotId: string): AdvanceError | undefined {
    return AdvFrequencyControlManager.consumeAdspotRequest(adspotId, true)
  }

  /**
   * 展示前只校验广告位的曝光和点击上限，计数由事件回调提交。
   * @param adspotId 聚合广告位 ID。
   * @returns 允许展示时返回 undefined，达到曝光或点击上限时返回 AdvanceError。
   */
  static canDisplayAdForAdspotId(adspotId: string): AdvanceError | undefined {
    if (!adspotId) {
      return undefined
    }
    const key = AdvFrequencyControlManager.recordKey(AdspotRecordKeyPrefix, adspotId)
    const record = AdvFrequencyControlManager.readRecord(key)
    return AdvFrequencyControlManager.adspotDisplayError(record, AdvFrequencyControlManager.adspotConfig(adspotId))
  }

  /**
   * 提交一次有效曝光计数，调用方负责同一次曝光的去重。
   * @param adspotId 聚合广告位 ID。
   */
  static recordValidImpressionForAdspotId(adspotId: string): void {
    AdvFrequencyControlManager.updateRecord(adspotId, AdspotRecordKeyPrefix, (record) => {
      record.impressionCount += 1
    })
  }

  /**
   * 提交一次点击计数，调用方负责同一次点击的去重。
   * @param adspotId 聚合广告位 ID。
   */
  static recordClickForAdspotId(adspotId: string): void {
    AdvFrequencyControlManager.updateRecord(adspotId, AdspotRecordKeyPrefix, (record) => {
      record.clickCount += 1
    })
  }

  /**
   * 按 sdk_id 校验渠道设备频控。命中广告缓存时只校验曝光和点击上限。
   * 实际请求通过后记录次数和时间，缺省 request_limit 时仍记录。
   * @param supplier 渠道广告源。
   * @param usingCachedAd 本次是否复用渠道广告缓存。
   * @returns 通过时返回 undefined，触发频控时返回 AdvanceError。
   */
  static consumeRequestQuotaForSupplier(supplier: AdvanceSupplierModel, usingCachedAd: boolean): AdvanceError | undefined {
    if (usingCachedAd) {
      return AdvFrequencyControlManager.canDisplayAdForSupplier(supplier)
    }
    return AdvFrequencyControlManager.consumeSupplierRequest(supplier)
  }

  /**
   * 渠道预加载只校验并消费设备每日请求次数，命中广告缓存时直接通过。
   * @param supplier 渠道广告源。
   * @param usingCachedAd 本次是否复用渠道广告缓存。
   * @returns 通过时返回 undefined，达到渠道日请求上限时返回 AdvanceError。
   */
  static consumePreloadRequestCountForSupplier(supplier: AdvanceSupplierModel,
    usingCachedAd: boolean): AdvanceError | undefined {
    if (usingCachedAd) {
      return undefined
    }
    return AdvFrequencyControlManager.consumeSupplierRequest(supplier, true)
  }

  /**
   * 展示前校验该渠道的曝光和点击上限。
   * @param supplier 待展示的渠道广告源。
   * @returns 允许展示时返回 undefined，达到曝光或点击上限时返回 AdvanceError。
   */
  static canDisplayAdForSupplier(supplier: AdvanceSupplierModel): AdvanceError | undefined {
    if (!supplier.sdk_id) {
      return undefined
    }
    const key = AdvFrequencyControlManager.recordKey(SupplierRecordKeyPrefix, supplier.sdk_id)
    const record = AdvFrequencyControlManager.readRecord(key)
    return AdvFrequencyControlManager.supplierDisplayError(record, supplier.request_limit)
  }

  /**
   * 提交一次渠道有效曝光计数，调用方负责同一广告对象内去重。
   * @param supplier 产生有效曝光的渠道广告源。
   */
  static recordValidImpressionForSupplier(supplier: AdvanceSupplierModel): void {
    AdvFrequencyControlManager.updateRecord(supplier.sdk_id, SupplierRecordKeyPrefix, (record) => {
      record.impressionCount += 1
    })
  }

  /**
   * 提交一次渠道点击计数，调用方负责同一广告对象内去重。
   * @param supplier 发生点击的渠道广告源。
   */
  static recordClickForSupplier(supplier: AdvanceSupplierModel): void {
    AdvFrequencyControlManager.updateRecord(supplier.sdk_id, SupplierRecordKeyPrefix, (record) => {
      record.clickCount += 1
    })
  }

  private static consumeAdspotRequest(adspotId: string, preload: boolean = false): AdvanceError | undefined {
    if (!adspotId) {
      return undefined
    }
    const key = AdvFrequencyControlManager.recordKey(AdspotRecordKeyPrefix, adspotId)
    const record = AdvFrequencyControlManager.readRecord(key)
    const config = AdvFrequencyControlManager.adspotConfig(adspotId)
    if (!preload) {
      const error = AdvFrequencyControlManager.adspotDisplayError(record, config)
      if (error) {
        return error
      }
    }
    if (AdvFrequencyControlManager.reachedLimit(record.requestCount, config?.req_limit)) {
      return new AdvanceError(ADV_ERR_REQUEST_DAILY_LIMIT, '广告位达到日请求次数上限')
    }
    const now = preload ? undefined : systemDateTime.getTime()
    if (now !== undefined && AdvFrequencyControlManager.isRequestIntervalLimited(record, now, config?.req_interval)) {
      return new AdvanceError(ADV_ERR_REQUEST_INTERVAL_LIMIT, '广告位请求间隔未满足')
    }
    AdvFrequencyControlManager.recordRequest(key, record, now)
    return undefined
  }

  private static consumeSupplierRequest(supplier: AdvanceSupplierModel, preload: boolean = false):
    AdvanceError | undefined {
    if (!supplier.sdk_id) {
      return undefined
    }
    const key = AdvFrequencyControlManager.recordKey(SupplierRecordKeyPrefix, supplier.sdk_id)
    const record = AdvFrequencyControlManager.readRecord(key)
    const config = supplier.request_limit
    if (!preload) {
      const error = AdvFrequencyControlManager.supplierDisplayError(record, config)
      if (error) {
        return error
      }
    }
    if (AdvFrequencyControlManager.reachedLimit(record.requestCount, config?.device_daily_req_limit)) {
      return new AdvanceError(ADV_ERR_SUPPLIER_REQUEST_DAILY_LIMIT, '渠道达到设备日请求次数上限')
    }
    const now = preload ? undefined : systemDateTime.getTime()
    if (now !== undefined &&
      AdvFrequencyControlManager.isRequestIntervalLimited(record, now, config?.device_request_interval)) {
      return new AdvanceError(ADV_ERR_SUPPLIER_REQUEST_INTERVAL_LIMIT, '渠道设备请求间隔未满足')
    }
    AdvFrequencyControlManager.recordRequest(key, record, now)
    return undefined
  }

  private static adspotDisplayError(record: AdvFrequencyRecord, config?: AdvanceAdspotConfig): AdvanceError | undefined {
    if (AdvFrequencyControlManager.reachedLimit(record.impressionCount, config?.imp_limit)) {
      return new AdvanceError(ADV_ERR_IMPRESSION_DAILY_LIMIT, '广告位达到日有效曝光次数上限')
    }
    if (AdvFrequencyControlManager.reachedLimit(record.clickCount, config?.click_limit)) {
      return new AdvanceError(ADV_ERR_CLICK_DAILY_LIMIT, '广告位达到日点击次数上限')
    }
    return undefined
  }

  private static supplierDisplayError(record: AdvFrequencyRecord, config?: AdvanceSupplierRequestLimit):
    AdvanceError | undefined {
    if (AdvFrequencyControlManager.reachedLimit(record.impressionCount, config?.device_daily_imp_limit)) {
      return new AdvanceError(ADV_ERR_SUPPLIER_IMPRESSION_DAILY_LIMIT, '渠道达到设备日有效曝光次数上限')
    }
    if (AdvFrequencyControlManager.reachedLimit(record.clickCount, config?.device_daily_click_limit)) {
      return new AdvanceError(ADV_ERR_SUPPLIER_CLICK_DAILY_LIMIT, '渠道达到设备日点击次数上限')
    }
    return undefined
  }

  private static reachedLimit(count: number, limit: number = 0): boolean {
    return limit > 0 && count >= limit
  }

  private static isRequestIntervalLimited(record: AdvFrequencyRecord, now: number, interval: number = 0): boolean {
    const elapsed = now - record.lastRequestTimestamp
    return interval > 0 && record.lastRequestTimestamp > 0 && elapsed >= 0 && elapsed < interval
  }

  private static recordRequest(key: string, record: AdvFrequencyRecord, timestamp?: number): void {
    record.requestCount += 1
    if (timestamp !== undefined) {
      record.lastRequestTimestamp = timestamp
    }
    AdvFrequencyControlManager.saveRecord(key, record)
  }

  private static adspotConfig(adspotId: string): AdvanceAdspotConfig | undefined {
    try {
      const configs = AdvConfigCacheManager.sdkConfig()?.adspot_configs
      if (!configs) {
        return undefined
      }
      if (configs[adspotId] && Object.keys(configs).includes(adspotId)) {
        return configs[adspotId]
      }
      // 兼容服务端字典键和 adspot_id 不一致的配置。
      return Object.values(configs).find((config: AdvanceAdspotConfig): boolean => config?.adspot_id === adspotId)
    } catch (e) {
      BYLog.printE(e)
      return undefined
    }
  }

  private static updateRecord(id: string, keyPrefix: string, update: (record: AdvFrequencyRecord) => void): void {
    if (!id) {
      return
    }
    const key = AdvFrequencyControlManager.recordKey(keyPrefix, id)
    const record = AdvFrequencyControlManager.readRecord(key)
    update(record)
    AdvFrequencyControlManager.saveRecord(key, record)
  }

  private static recordKey(keyPrefix: string, id: string): string {
    const appId = AdvanceSetting.get().appId
    return `${keyPrefix}:${appId.length}:${appId}:${id}`
  }

  private static readRecord(key: string): AdvFrequencyRecord {
    let stored: AdvFrequencyRecord | undefined
    try {
      const contents = BYPreferencesUtil.getStringSync(key, '', FrequencyPreferenceName)
      if (contents) {
        stored = JSON.parse(contents) as AdvFrequencyRecord
      }
    } catch (e) {
      BYLog.printE(e)
    }

    const date = new Date(systemDateTime.getTime())
    const month = String(date.getMonth() + 1).padStart(2, '0')
    const day = String(date.getDate()).padStart(2, '0')
    const today = `${date.getFullYear()}-${month}-${day}`
    const sameDay = stored?.dayIdentifier === today
    const record: AdvFrequencyRecord = {
      dayIdentifier: today,
      requestCount: sameDay ? AdvFrequencyControlManager.storedNumber(stored?.requestCount) : 0,
      impressionCount: sameDay ? AdvFrequencyControlManager.storedNumber(stored?.impressionCount) : 0,
      clickCount: sameDay ? AdvFrequencyControlManager.storedNumber(stored?.clickCount) : 0,
      // 请求间隔跨自然日生效。
      lastRequestTimestamp: AdvFrequencyControlManager.storedNumber(stored?.lastRequestTimestamp)
    }
    if (!sameDay) {
      AdvFrequencyControlManager.saveRecord(key, record)
    }
    return record
  }

  private static storedNumber(value?: number): number {
    return value !== undefined && Number.isSafeInteger(value) && value >= 0 ? value : 0
  }

  private static saveRecord(key: string, record: AdvFrequencyRecord): void {
    try {
      BYPreferencesUtil.putSync(key, JSON.stringify(record), FrequencyPreferenceName)
    } catch (e) {
      BYLog.printE(e)
    }
  }
}
