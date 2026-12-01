import { common } from '@kit.AbilityKit'
import { relationalStore } from '@kit.ArkData'
import { util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { BYLog } from '../../../basic/BYLog'
import { AdvTKEvent } from './AdvTKEvent'

// RDB 确认数据库损坏时返回此错误码。
const CorruptedDatabaseCode = 14800011

/** 调度器串行调用的 TK 存储接口。存储失败时通过 Promise 抛出错误。 */
export interface AdvTKStore {
  /** 完整恢复待发送事件。 */
  loadEvents(): Promise<AdvTKEvent[]>
  /** 按任务 ID 写入一条事件。 */
  saveEvent(event: AdvTKEvent): Promise<void>
  /** 删除指定任务。 */
  removeEvent(event: AdvTKEvent): Promise<void>
}

/** 使用应用私有 RDB 持久化 TK 任务。每个任务独占一行。 */
export class AdvTKEventStore implements AdvTKStore {
  private readonly context: common.Context
  private readonly config: relationalStore.StoreConfig = {
    name: 'tk.db',
    customDir: 'AdvanceSDK/TK',
    securityLevel: relationalStore.SecurityLevel.S1,
    allowRebuild: false
  }
  private database?: relationalStore.RdbStore
  private loaded: boolean = false

  constructor(context: common.Context) {
    this.context = context
  }

  /** 启动恢复时隔离坏记录。RDB 确认整库损坏时，本次调用重建一次。 */
  async loadEvents(): Promise<AdvTKEvent[]> {
    this.loaded = false
    let events: AdvTKEvent[]
    try {
      events = await this.readEvents()
    } catch (error) {
      if ((error as BusinessError).code !== CorruptedDatabaseCode) {
        throw (error as Error)
      }
      if (this.database) {
        await this.database.close()
        this.database = undefined
      }
      BYLog.warn('AdvTK 启动恢复时检测到数据库损坏，重建 TK 数据库')
      await relationalStore.deleteRdbStore(this.context, this.config)
      events = await this.readEvents()
    }
    this.loaded = true
    return events
  }

  async saveEvent(event: AdvTKEvent): Promise<void> {
    const database = this.writableDatabase()
    const payload = util.TextEncoder.create().encodeInto(JSON.stringify(event))
    await database.executeSql('INSERT OR REPLACE INTO tk_events (task_id, payload) VALUES (?, ?)',
      [event.taskId, payload])
  }

  async removeEvent(event: AdvTKEvent): Promise<void> {
    await this.writableDatabase().executeSql('DELETE FROM tk_events WHERE task_id = ?', [event.taskId])
  }

  private writableDatabase(): relationalStore.RdbStore {
    if (!this.loaded || !this.database) {
      throw new Error('TK 存储尚未完成恢复')
    }
    return this.database
  }

  private async open(): Promise<relationalStore.RdbStore> {
    if (this.database) {
      return this.database
    }
    const database = await relationalStore.getRdbStore(this.context, this.config)
    try {
      await database.executeSql('CREATE TABLE IF NOT EXISTS tk_events ' +
        '(task_id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL)')
      await database.executeSql('CREATE TABLE IF NOT EXISTS tk_quarantine ' +
        '(id INTEGER PRIMARY KEY, task_id TEXT NOT NULL, payload BLOB NOT NULL, reason TEXT NOT NULL, created_at INTEGER NOT NULL)')
      this.database = database
      return database
    } catch (error) {
      await database.close()
      throw (error as Error)
    }
  }

  private async readEvents(): Promise<AdvTKEvent[]> {
    const database = await this.open()
    const rows = await database.querySql('SELECT rowid, task_id, CAST(payload AS BLOB) FROM tk_events')
    const events: AdvTKEvent[] = []
    const invalidRows: number[] = []
    const decoder = util.TextDecoder.create('utf-8', { fatal: true })
    try {
      const count = rows.rowCount
      if (count < 0) {
        // 读取列可取得游标的原始 RDB 错误码，例如 14800011。
        rows.isColumnNull(0)
        throw new Error('读取 TK 任务数量失败')
      }
      for (let index = 0; index < count; index++) {
        if (!rows.goToNextRow()) {
          rows.isColumnNull(0)
          throw new Error('读取 TK 任务失败')
        }
        const rowId = rows.getLong(0)
        const taskId = rows.getString(1)
        const payload = rows.getBlob(2)
        let event: AdvTKEvent | undefined
        try {
          event = AdvTKEvent.fromJson(decoder.decodeToString(payload))
        } catch (_) {
          // 无法解码的任务由隔离表保留原始数据。
        }
        if (event && event.taskId === taskId) {
          events.push(event)
        } else {
          invalidRows.push(rowId)
        }
      }
    } finally {
      rows.close()
    }
    // 完整读取后再处理坏行，读取失败由调度器按存储错误重试。
    for (const rowId of invalidRows) {
      this.quarantineRow(database, rowId)
    }
    return events
  }

  private quarantineRow(database: relationalStore.RdbStore, rowId: number): void {
    database.beginTransaction()
    try {
      database.executeSync('INSERT INTO tk_quarantine (task_id, payload, reason, created_at) ' +
        'SELECT task_id, payload, ?, ? FROM tk_events WHERE rowid = ?', ['Invalid task data', Date.now(), rowId])
      database.executeSync('DELETE FROM tk_events WHERE rowid = ?', [rowId])
      database.commit()
    } catch (error) {
      try {
        database.rollBack()
      } catch (rollbackError) {
        BYLog.printE(rollbackError)
      }
      throw (error as Error)
    }
    BYLog.debug(`AdvTK 已隔离损坏任务，rowId=${rowId}`)
  }
}
