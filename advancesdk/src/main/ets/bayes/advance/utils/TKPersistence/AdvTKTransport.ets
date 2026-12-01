import { BusinessError } from '@kit.BasicServicesKit'
import { http } from '@kit.NetworkKit'
import { BYLog } from '../../../basic/BYLog'
import { AdvTKEvent } from './AdvTKEvent'

const ResourceTimeout = 15000
const UnsupportedProtocolCode = 2300001
const InvalidURLCode = 2300003

/** 一次 TK 请求的结果。缺少 HTTP 状态码时由调度器按网络失败处理。 */
export interface AdvTKResponse {
  statusCode?: number
  headers?: Object
  invalidURL?: boolean
}

export interface AdvTKTransporting {
  /** 发出一条 GET，返回取消函数。timeout 的单位为毫秒。 */
  sendURL(url: string, timeout: number, completion: (response: AdvTKResponse) => void): () => void
}

/** 发送 TK GET 并返回 HTTP 状态和原始响应头。 */
export class AdvTKTransport implements AdvTKTransporting {
  sendURL(url: string, timeout: number, completion: (response: AdvTKResponse) => void): () => void {
    if (!AdvTKEvent.isValidURLString(url)) {
      completion({ invalidURL: true })
      return () => {}
    }

    let request: http.HttpRequest | undefined
    let resourceTimer: number = 0
    let finished = false
    const cancel = (): void => {
      if (finished) {
        return
      }
      finished = true
      clearTimeout(resourceTimer)
      try {
        request?.destroy()
      } catch (error) {
        BYLog.printE(error)
      }
    }
    const complete = (result: AdvTKResponse): void => {
      if (!finished) {
        cancel()
        completion(result)
      }
    }

    try {
      const headers: Record<string, string> = { 'Cache-Control': 'no-cache, no-store' }
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: headers,
        usingCache: false,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: timeout,
        readTimeout: timeout
      }
      request = http.createHttp()
      resourceTimer = setTimeout(() => complete({}), ResourceTimeout)
      request.request(url, options, (error, response) => {
        if (error || !response) {
          complete({ headers: response?.header,
            invalidURL: AdvTKTransport.isInvalidURLCode(error?.code) })
          return
        }
        complete({ statusCode: response.responseCode, headers: response.header })
      })
    } catch (error) {
      complete({ invalidURL: AdvTKTransport.isInvalidURLCode((error as BusinessError).code) })
    }
    return cancel
  }

  private static isInvalidURLCode(code?: number): boolean {
    return code === UnsupportedProtocolCode || code === InvalidURLCode
  }
}
