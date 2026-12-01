import { ApplicationStateChangeCallback, appManager, common } from '@kit.AbilityKit'
import { process, util } from '@kit.ArkTS'
import { commonEventManager } from '@kit.BasicServicesKit'
import { connection } from '@kit.NetworkKit'
import { BYApp } from '../../../basic/BYApp'
import { BYLog } from '../../../basic/BYLog'
import { AdvanceAdnReportTKEventType } from '../../define/AdvanceDefine'
import { AdvTKEvent } from './AdvTKEvent'
import { AdvTKEventStore, AdvTKStore } from './AdvTKEventStore'
import { AdvTKResponse, AdvTKTransport, AdvTKTransporting } from './AdvTKTransport'

const MaximumConcurrentRequests = 3
const RequestTimeout = 5000
// 存储失败独立重试，不消耗网络请求次数。
const StorageRetryInterval = 5000
const BaseRetryDelay = 5000
const MaximumRetryDelay = 120000
// 首次发送之外最多补发 10 次，任务有效期从入队时开始计算。
const MaximumRetries = 10
const EventLifetime = 24 * 60 * 60 * 1000

class AdvTKAttempt {
  cancel?: () => void
}

class AdvTKApplicationStateCallback extends ApplicationStateChangeCallback {
  private readonly changeState: (active: boolean) => void

  constructor(changeState: (active: boolean) => void) {
    super()
    this.changeState = changeState
  }

  onApplicationForeground(): void {
    this.changeState(true)
  }

  onApplicationBackground(): void {
    this.changeState(false)
  }
}

/** TK 的持久化、恢复和补发入口。每个已完成参数替换的 URL 对应一个独立任务。 */
export class AdvTKReportManager {
  private static instance?: AdvTKReportManager

  private readonly store: AdvTKStore
  private readonly transport: AdvTKTransporting
  private readonly clock: () => number
  private readonly context?: common.ApplicationContext
  private readonly events: Map<string, AdvTKEvent> = new Map()
  private readonly persistedIds: Set<string> = new Set()
  private readonly dirtyIds: Set<string> = new Set()
  private readonly removingIds: Set<string> = new Set()
  private readonly inFlight: Map<string, AdvTKAttempt> = new Map()
  private queue: Promise<void> = Promise.resolve()
  private timer?: number
  private netConnection?: connection.NetConnection
  private systemEventSubscriber?: commonEventManager.CommonEventSubscriber
  private nextStorageAttemptAt: number = 0
  private restored: boolean = false
  private started: boolean = false
  private applicationActive: boolean = true

  /** 获取当前进程的 TK 组件实例。 */
  static sharedInstance(): AdvTKReportManager {
    if (!AdvTKReportManager.instance) {
      const context = BYApp.getApplicationContext()
      AdvTKReportManager.instance = new AdvTKReportManager(
        new AdvTKEventStore(context), new AdvTKTransport(), () => Date.now(), context)
    }
    return AdvTKReportManager.instance
  }

  private constructor(store: AdvTKStore, transport: AdvTKTransporting, clock: () => number,
    context?: common.ApplicationContext) {
    this.store = store
    this.transport = transport
    this.clock = clock
    this.context = context
  }

  /** 启动组件，恢复本地任务并调度到期的请求。可重复调用。 */
  start(): Promise<void> {
    return this.dispatch(async () => {
      this.startIfNeeded()
      await this.drain()
    })
  }

  /**
   * 入队并保存待发送的 TK URL，组件尚未启动时同时触发恢复。
   * appId 随任务保存，恢复和补发始终使用该任务的原始 URL。
   * 返回的 Promise 表示本轮调度完成，存储失败时由组件继续重试。
   */
  enqueueURLs(urls: string[], appId: string, eventType: AdvanceAdnReportTKEventType): Promise<void> {
    const snapshot = urls.slice()
    const createdAt = this.clock()
    // 先恢复并检查已有任务，再写入本批新事件。
    this.start()
    return this.dispatch(async () => {
      for (const url of snapshot) {
        if (!AdvTKEvent.isValidURLString(url) || !AdvTKEvent.isValidEventType(eventType)) {
          BYLog.warn(`AdvTK 丢弃无效事件，eventType=${eventType}`)
          continue
        }
        const event = new AdvTKEvent()
        event.taskId = util.generateRandomUUID()
        event.appId = appId ?? ''
        event.url = url
        event.eventType = eventType
        event.createdAt = createdAt
        event.expiresAt = createdAt + EventLifetime
        event.nextRetryAt = createdAt
        this.events.set(event.taskId, event)
        this.dirtyIds.add(event.taskId)
      }
      await this.drain()
    })
  }

  /** 检查到期任务，发送时间仍受退避和 Retry-After 限制。 */
  flush(): Promise<void> {
    return this.dispatch(() => this.drain())
  }

  private dispatch(action: () => Promise<void>): Promise<void> {
    this.queue = this.queue.then(action).catch((error: Error) => {
      BYLog.printE(error)
    })
    return this.queue
  }

  private startIfNeeded(): void {
    if (this.started) {
      return
    }
    this.started = true
    if (this.context) {
      // 恢复和落盘立即执行，新请求等待应用状态。
      this.applicationActive = false
      this.observeApplication(this.context)
      this.observeNetwork()
      this.observeSystemEvents()
    }
  }

  private async observeApplication(context: common.ApplicationContext): Promise<void> {
    let receivedStateChange = false
    try {
      context.on('applicationStateChange', new AdvTKApplicationStateCallback((active: boolean) => {
        receivedStateChange = true
        this.applicationActive = active
        this.flush()
      }))
    } catch (error) {
      BYLog.printE(error)
    }
    try {
      const processes = await context.getRunningProcessInformation()
      if (!receivedStateChange) {
        const current = processes.find((entry) => entry.pid === process.pid)
        this.applicationActive = current?.state !== appManager.ProcessState.STATE_BACKGROUND
      }
    } catch (error) {
      BYLog.printE(error)
      if (!receivedStateChange) {
        this.applicationActive = true
      }
    }
    this.flush()
  }

  private observeNetwork(): void {
    try {
      this.netConnection = connection.createNetConnection()
      this.netConnection.on('netAvailable', () => {
        this.flush()
      })
      this.netConnection.register((error) => {
        if (error) {
          BYLog.printE(error)
        }
      })
    } catch (error) {
      BYLog.printE(error)
    }
  }

  private async observeSystemEvents(): Promise<void> {
    const events = commonEventManager.Support
    try {
      this.systemEventSubscriber = await commonEventManager.createSubscriber({
        events: [events.COMMON_EVENT_TIME_CHANGED, events.COMMON_EVENT_TIMEZONE_CHANGED,
          events.COMMON_EVENT_USER_UNLOCKED, events.COMMON_EVENT_SCREEN_UNLOCKED]
      })
      commonEventManager.subscribe(this.systemEventSubscriber, (error) => {
        if (error) {
          BYLog.printE(error)
          return
        }
        this.flush()
      })
    } catch (error) {
      BYLog.printE(error)
    }
  }

  private storageFailed(error: Error): void {
    this.nextStorageAttemptAt = this.clock() + StorageRetryInterval
    BYLog.warn('AdvTK 存储操作失败，等待重试')
    BYLog.printE(error)
  }

  private async restoreIfNeeded(): Promise<void> {
    if (this.restored || this.clock() < this.nextStorageAttemptAt) {
      return
    }
    try {
      const events = await this.store.loadEvents()
      for (const event of events) {
        this.events.set(event.taskId, event)
        this.persistedIds.add(event.taskId)
      }
      this.restored = true
    } catch (error) {
      this.storageFailed(error as Error)
    }
  }

  private async flushLocalChanges(): Promise<void> {
    if (!this.restored || this.clock() < this.nextStorageAttemptAt) {
      return
    }
    try {
      for (const taskId of this.removingIds) {
        await this.store.removeEvent(this.events.get(taskId)!)
        this.events.delete(taskId)
        this.persistedIds.delete(taskId)
        this.removingIds.delete(taskId)
      }
      for (const taskId of this.dirtyIds) {
        await this.store.saveEvent(this.events.get(taskId)!)
        this.persistedIds.add(taskId)
        this.dirtyIds.delete(taskId)
      }
    } catch (error) {
      this.storageFailed(error as Error)
    }
  }

  private retireEvent(event: AdvTKEvent, reason: string): void {
    const taskId = event.taskId
    if (this.removingIds.has(taskId)) {
      return
    }
    BYLog.debug(`AdvTK 结束任务 ${taskId}，原因：${reason}`)
    const attempt = this.inFlight.get(taskId)
    this.inFlight.delete(taskId)
    attempt?.cancel?.()
    this.dirtyIds.delete(taskId)
    if (this.persistedIds.has(taskId)) {
      // 已结束的任务遇到删除失败，只重试删除。
      this.removingIds.add(taskId)
    } else {
      this.events.delete(taskId)
    }
  }

  private cleanupEvents(): void {
    const now = this.clock()
    for (const event of this.events.values()) {
      if (event.expiresAt <= now) {
        this.retireEvent(event, '超过补发有效期')
      } else if (event.attemptCount > MaximumRetries && !this.inFlight.has(event.taskId)) {
        this.retireEvent(event, '达到最大重试次数')
      }
    }
  }

  private async sendEvent(event: AdvTKEvent): Promise<boolean> {
    const now = this.clock()
    if (event.expiresAt <= now) {
      this.retireEvent(event, '发送前超过补发有效期')
      return true
    }
    const sending = event.copy()
    sending.attemptCount++
    // 请求前保存尝试次数和退避，重启后按已保存的时间恢复。
    sending.nextRetryAt = Math.min(event.expiresAt, now + RequestTimeout + this.retryDelay(sending.attemptCount))
    try {
      await this.store.saveEvent(sending)
    } catch (error) {
      this.storageFailed(error as Error)
      return false
    }
    if (sending.expiresAt <= this.clock()) {
      this.retireEvent(sending, '落盘后超过补发有效期')
      return true
    }
    if (!this.applicationActive) {
      // 落盘过程中切到后台，恢复尚未发出请求的尝试状态。
      this.dirtyIds.add(event.taskId)
      return false
    }
    this.events.set(sending.taskId, sending)
    const attempt = new AdvTKAttempt()
    this.inFlight.set(sending.taskId, attempt)
    const complete = (response: AdvTKResponse): void => {
      this.dispatch(() => this.handleResponse(sending, attempt, response))
    }
    try {
      attempt.cancel = this.transport.sendURL(sending.url, RequestTimeout, complete)
    } catch (error) {
      BYLog.printE(error)
      complete({})
    }
    return true
  }

  private async handleResponse(event: AdvTKEvent, attempt: AdvTKAttempt, response: AdvTKResponse): Promise<void> {
    if (this.inFlight.get(event.taskId) !== attempt) {
      return
    }
    this.inFlight.delete(event.taskId)
    const status = response.statusCode ?? 0
    if (status >= 200 && status < 300) {
      this.retireEvent(event, `HTTP ${status}`)
    } else if (response.invalidURL || (status >= 400 && status < 500 && status !== 408 && status !== 429)) {
      this.retireEvent(event, `不可重试的响应，HTTP ${status}`)
    } else if (event.attemptCount > MaximumRetries) {
      this.retireEvent(event, '达到最大重试次数')
    } else {
      const retry = event.copy()
      const now = this.clock()
      retry.nextRetryAt = Math.min(event.expiresAt,
        Math.max(now + this.retryDelay(event.attemptCount), this.retryAfter(response.headers, now)))
      this.events.set(event.taskId, retry)
      this.dirtyIds.add(event.taskId)
    }
    await this.drain()
  }

  private retryDelay(attemptCount: number): number {
    return Math.min(MaximumRetryDelay, BaseRetryDelay * Math.pow(2, attemptCount - 1))
  }

  private retryAfter(headers: Object | undefined, now: number): number {
    if (!headers) {
      return 0
    }
    const key = Object.keys(headers).find((name: string) => name.toLowerCase() === 'retry-after')
    if (key === undefined) {
      return 0
    }
    const text = String((headers as Record<string, string>)[key]).trim()
    if (/^\+?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?$/i.test(text)) {
      const seconds = Number(text)
      return Number.isFinite(seconds) ? now + seconds * 1000 : 0
    }
    if (/^[A-Za-z]{3}, \d{2} [A-Za-z]{3} \d{4} \d{2}:\d{2}:\d{2} GMT$/.test(text)) {
      return Date.parse(text) || 0
    }
    return 0
  }

  private async drain(): Promise<void> {
    if (!this.started) {
      return
    }
    await this.restoreIfNeeded()
    this.cleanupEvents()
    await this.flushLocalChanges()
    if (this.restored && this.applicationActive && this.clock() >= this.nextStorageAttemptAt) {
      const ordered = Array.from(this.events.values())
      ordered.sort((a: AdvTKEvent, b: AdvTKEvent) => a.nextRetryAt - b.nextRetryAt || a.taskId.localeCompare(b.taskId))
      for (const event of ordered) {
        if (!this.applicationActive || this.inFlight.size >= MaximumConcurrentRequests) {
          break
        }
        if (event.nextRetryAt > this.clock() || this.inFlight.has(event.taskId) ||
          this.dirtyIds.has(event.taskId) || this.removingIds.has(event.taskId)) {
          continue
        }
        if (!await this.sendEvent(event)) {
          break
        }
      }
    }
    this.scheduleNextWake()
  }

  private scheduleNextWake(): void {
    if (this.timer !== undefined) {
      clearTimeout(this.timer)
      this.timer = undefined
    }
    const now = this.clock()
    let deadline = Number.POSITIVE_INFINITY
    if (!this.restored || this.dirtyIds.size > 0 || this.removingIds.size > 0) {
      deadline = Math.max(now, this.nextStorageAttemptAt)
    }
    const canSend = this.applicationActive && this.restored && this.inFlight.size < MaximumConcurrentRequests
    for (const event of this.events.values()) {
      if (this.removingIds.has(event.taskId)) {
        continue
      }
      deadline = Math.min(deadline, event.expiresAt)
      if (canSend && !this.inFlight.has(event.taskId) && !this.dirtyIds.has(event.taskId)) {
        deadline = Math.min(deadline, Math.max(event.nextRetryAt, this.nextStorageAttemptAt))
      }
    }
    if (Number.isFinite(deadline)) {
      const delay = Math.max(50, Math.min(3600000, deadline - now))
      this.timer = setTimeout(() => {
        this.timer = undefined
        this.flush()
      }, delay)
    }
  }
}
