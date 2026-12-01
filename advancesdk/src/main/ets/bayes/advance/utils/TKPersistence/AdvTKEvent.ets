import { url, util } from '@kit.ArkTS'
import { AdvanceAdnReportTKEventType } from '../../define/AdvanceDefine'

const MaximumURLBytes = 16 * 1024

/** 每条事件保存一个已完成参数替换的 TK URL，时间字段使用毫秒。 */
export class AdvTKEvent {
  taskId: string = ''
  appId: string = ''
  url: string = ''
  eventType: AdvanceAdnReportTKEventType = AdvanceAdnReportTKEventType.loaded
  createdAt: number = 0
  expiresAt: number = 0
  nextRetryAt: number = 0
  /** 首次发送也计入尝试次数，每次发起请求前落盘。 */
  attemptCount: number = 0

  /** 确认待发送地址是有效的 HTTP 或 HTTPS URL。 */
  static isValidURLString(value: string): boolean {
    if (typeof value !== 'string' || !/^https?:\/\/[^/?#\\\s]/i.test(value) ||
      util.TextEncoder.create().encodeInto(value).byteLength > MaximumURLBytes) {
      return false
    }
    try {
      return url.URL.parseURL(value).hostname.length > 0
    } catch (_) {
      return false
    }
  }

  /** 校验事件类型是否在 SDK 已定义的 TK 事件范围内。 */
  static isValidEventType(eventType: AdvanceAdnReportTKEventType): boolean {
    return Number.isInteger(eventType) && eventType >= AdvanceAdnReportTKEventType.loaded &&
      eventType <= AdvanceAdnReportTKEventType.bidWin
  }

  /** 从持久化数据恢复事件，字段损坏时返回 undefined。 */
  static fromJson(payload: string): AdvTKEvent | undefined {
    try {
      const event = JSON.parse(payload) as AdvTKEvent
      if (!event || typeof event.taskId !== 'string' || !event.taskId || typeof event.appId !== 'string' ||
        !AdvTKEvent.isValidURLString(event.url) || !AdvTKEvent.isValidEventType(event.eventType) ||
        !AdvTKEvent.isValidTime(event.createdAt) || !AdvTKEvent.isValidTime(event.expiresAt) ||
        !AdvTKEvent.isValidTime(event.nextRetryAt) || event.expiresAt < event.createdAt ||
        !Number.isInteger(event.attemptCount) || event.attemptCount < 0 || event.attemptCount > 0xFFFFFFFF) {
        return undefined
      }
      return AdvTKEvent.copyOf(event)
    } catch (_) {
      return undefined
    }
  }

  /** 创建独立副本，供调度器在持久化后更新任务状态。 */
  copy(): AdvTKEvent {
    return AdvTKEvent.copyOf(this)
  }

  private static isValidTime(value: number): boolean {
    return Number.isFinite(value) && value >= 0
  }

  private static copyOf(source: AdvTKEvent): AdvTKEvent {
    const event = new AdvTKEvent()
    event.taskId = source.taskId
    event.appId = source.appId
    event.url = source.url
    event.eventType = source.eventType
    event.createdAt = source.createdAt
    event.expiresAt = source.expiresAt
    event.nextRetryAt = source.nextRetryAt
    event.attemptCount = source.attemptCount
    return event
  }
}
