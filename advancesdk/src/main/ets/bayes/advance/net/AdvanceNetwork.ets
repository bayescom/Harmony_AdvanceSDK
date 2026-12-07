import http from '@ohos.net.http';
import bundleManager from '@ohos.bundle.bundleManager';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { BYLog } from '../../basic/BYLog';
import { AdvanceSDKConfig } from '../cache/AdvConfigCacheManager';
import { AdvCustomAdnListInfo } from '../cache/AdvCustomAdnCacheManager';
import { AdvanceSetting } from '../config/AdvanceSetting';
import { AdvanceConstant } from '../define/AdvanceConstant';
import {
  AdvanceError,
  ADV_ERR_DATA_NULL,
  ADV_ERR_NET_UNSUPPORT_TYPE,
  ADV_ERR_NET_FAILED,
  ADV_ERR_NET_EXCEPTION,
  ADV_ERR_NET_TIME_OUT
} from '../define/AdvanceError';
import { AdvanceStrategyModel } from '../model/AdvanceNetModel';
import { AdvImageUploadResult, AdvNetworkImageFile } from '../model/AdvImageUploadResult';


const TAG = "【AdvanceNetwork】";
const baseUrl = "http://cruiser.bayescom.cn/"
const baseUrlHttps = "https://cruiser.bayescom.cn/"
const MaxImageBytes = 5 * 1024 * 1024
const MaxImageUploadBytes = 20 * 1024 * 1024
const ImageMimeTypes: Map<string, string> = new Map([
  ['jpg', 'image/jpeg'],
  ['jpeg', 'image/jpeg'],
  ['png', 'image/png'],
  ['gif', 'image/gif'],
  ['webp', 'image/webp'],
  ['bmp', 'image/bmp']
])

export default class AdvanceNetwork {
  private static instance: AdvanceNetwork;

  static shared(): AdvanceNetwork {
    if (AdvanceNetwork.instance === undefined) {
      AdvanceNetwork.instance = new AdvanceNetwork();
    }
    return AdvanceNetwork.instance;
  }

  // 获取策略信息
  async getStrategy(body?: string | Object | ArrayBuffer): Promise<AdvanceStrategyModel> {
    let reqUrl = `${getBaseUrl()}cruiser`
    const result = await sendRequest(reqUrl, http.RequestMethod.POST, body, http.HttpDataType.OBJECT, true)
    if (result.code !== 200) {
      return Promise.reject(new AdvanceError(result.code, result.msg))
    }
    if (!result.data) {
      return Promise.reject(new AdvanceError(ADV_ERR_DATA_NULL, '策略信息为空'))
    }
    const json = result.data as AdvanceStrategyModel
    return AdvanceStrategyModel.fromJson(json)
  }

  // 普通的上报请求，get方式
  async reportUrl(oriUrl: string): Promise<boolean> {
    const result = await sendRequest(oriUrl, http.RequestMethod.GET)
    return result.code === 200
  }

  // 服务端激励验证
  async verifyServerSideRewardedURL(oriUrl: string, parameters: Record<string, string | number>): Promise<ESObject> {
    const result = await sendRequest(oriUrl, http.RequestMethod.POST, parameters, http.HttpDataType.OBJECT, true)
    return result.data as ESObject
  }

  // 提交素材巡检信息
  async reportMaterialInspection(parameters: Record<string, string | number | string[]>): Promise<ESObject> {
    const result = await sendRequest(getBaseUrl() + 'sdk_audit', http.RequestMethod.POST, parameters,
      http.HttpDataType.OBJECT, true)
    if (result.code !== 200) {
      return Promise.reject(new AdvanceError(result.code, result.msg))
    }
    const data: ESObject = result.data as ESObject
    if (!data || (typeof data.code !== 'number' && typeof data.code !== 'string')) {
      return Promise.reject(new AdvanceError(ADV_ERR_NET_UNSUPPORT_TYPE, '素材巡检响应格式错误'))
    }
    return data
  }

  // 获取自定义AdnList信息
  async getCustomAdnListInfo(version?: string): Promise<AdvCustomAdnListInfo> {
    const reqUrl = `${getBaseUrl()}custom_adn`
    const parameters: Record<string, string | number> = {"appid": AdvanceSetting.get().appId, "version": version ?? ""}
    const result = await sendRequest(reqUrl, http.RequestMethod.GET, parameters, http.HttpDataType.OBJECT, true)
    if (result.code !== 200) {
      return Promise.reject(new AdvanceError(result.code, result.msg))
    }
    if (!result.data) {
      return Promise.reject(new AdvanceError(ADV_ERR_DATA_NULL, '自定义ADN配置为空'))
    }
    return result.data as AdvCustomAdnListInfo
  }

  // 获取 SDK 通用配置。
  async getSDKCommonConfig(appId: string = AdvanceSetting.get().appId): Promise<AdvanceSDKConfig> {
    const reqUrl = `${getBaseUrl()}advance_sdk_config`
    const bundleInfo = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION)
    const parameters: Record<string, string> = {
      'appid': appId,
      'appver': bundleInfo.versionName,
      'sdkver': AdvanceConstant.ADV_SDK_VERSION_NAME
    }
    const result = await sendRequest(reqUrl, http.RequestMethod.POST, parameters, http.HttpDataType.OBJECT, true)
    if (result.code !== 200) {
      return Promise.reject(new AdvanceError(result.code, result.msg))
    }
    if (!result.data) {
      return Promise.reject(new AdvanceError(ADV_ERR_DATA_NULL, 'SDK通用配置为空'))
    }
    return result.data as AdvanceSDKConfig
  }

  /**
   * 上传 1～9 张图片，单张最多 5 MB，完整 multipart 请求最多 20 MB。
   * 服务端返回的部分成功和全部失败结果均由调用方按批次结果处理。
   */
  async uploadImageFiles(imageFiles: AdvNetworkImageFile[]): Promise<AdvImageUploadResult> {
    if (!Array.isArray(imageFiles) || imageFiles.length === 0 || imageFiles.length > 9) {
      return Promise.reject(new AdvanceError(1, '单次上传图片数量须为 1～9 张'))
    }

    const boundary = 'Advance-' + util.generateRandomUUID()
    const encoder = util.TextEncoder.create()
    const lineBreak = encoder.encodeInto('\r\n')
    const end = encoder.encodeInto('--' + boundary + '--\r\n')
    const parts: Uint8Array[] = []
    let size = end.byteLength
    for (const file of imageFiles) {
      if (!file || !(file.data instanceof ArrayBuffer) || !file.data.byteLength ||
        typeof file.fileName !== 'string' || !file.fileName || /[\/"\\\r\n\u0000]/.test(file.fileName)) {
        return Promise.reject(new AdvanceError(2, '图片数据或文件名无效'))
      }
      const dot = file.fileName.lastIndexOf('.')
      const mimeType = dot > 0 ? ImageMimeTypes.get(file.fileName.slice(dot + 1).toLowerCase()) : undefined
      if (!mimeType) {
        return Promise.reject(new AdvanceError(2, '不支持该图片文件格式'))
      }
      if (file.data.byteLength > MaxImageBytes) {
        return Promise.reject(new AdvanceError(3, '单张图片不得超过 5 MB'))
      }

      const header = encoder.encodeInto('--' + boundary + '\r\n' +
        'Content-Disposition: form-data; name="images"; filename="' + file.fileName + '"\r\n' +
        'Content-Type: ' + mimeType + '\r\n\r\n')
      size += header.byteLength + file.data.byteLength + lineBreak.byteLength
      if (size > MaxImageUploadBytes) {
        return Promise.reject(new AdvanceError(3, '完整上传请求不得超过 20 MB'))
      }
      parts.push(header, new Uint8Array(file.data), lineBreak)
    }
    parts.push(end)

    const body = new Uint8Array(size)
    let offset = 0
    for (const part of parts) {
      body.set(part, offset)
      offset += part.byteLength
    }
    const result = await postUploadRequest(baseUrlHttps + 'upload_images', body.buffer,
      'multipart/form-data; boundary=' + boundary, 15000) as AdvImageUploadResult
    if (!Number.isFinite(result.code)) {
      return Promise.reject(new AdvanceError(ADV_ERR_NET_UNSUPPORT_TYPE, '图片上传响应格式错误'))
    }
    return result
  }

}

// 基础响应结构
export class BaseResponse {
  code: number = -1;
  msg: string = '';
  data: Object | undefined = undefined;
}

/**
 * 通用网络请求方法
 * @param url 请求地址
 * @param method 请求方法
 * @param expectDataType 返回数据类型
 * @param extraData 请求体
 * @param forceTimeout 超时
 * @returns 通用 BaseResponse 对象
 */
async function sendRequest(
  url: string,
  method: http.RequestMethod,
  extraData?: string | Object | ArrayBuffer,
  expectDataType: http.HttpDataType = http.HttpDataType.STRING,
  forceTimeout: boolean = false
): Promise<BaseResponse> {
  return new Promise<BaseResponse>((resolve) => {
    let res = new BaseResponse(); // 🌟 实例化通用响应对象
    let hasResult = false;
    let httpRequest: http.HttpRequest | null = null;

    try {
      if (forceTimeout) {
        let tim = setTimeout(() => {
          try {
            if (hasResult) {
              BYLog.debug(TAG + `接口已返回，不再校验超时`)
              clearTimeout(tim)
              return
            }
            BYLog.warn(TAG + 'sendRequest timeout')
            hasResult = true;
            res.code = ADV_ERR_NET_TIME_OUT;
            res.msg = `接口请求超时未响应`;
            resolve(res);
            clearTimeout(tim);
            if (httpRequest) {
              httpRequest.destroy(); // 超时了就销毁请求，防止后续重复触发
            }
          } catch (e) {
            BYLog.printE(e)
          }
        }, 5000)
      }

      if (method === http.RequestMethod.POST && !extraData) {
        extraData = new Object();
      }

      httpRequest = http.createHttp();
      BYLog.debug(TAG + `start request, url: ${url}, method: ${method}`);

      let reqOption: http.HttpRequestOptions = {
        method: method,
        expectDataType: expectDataType,
        extraData: extraData,
        readTimeout: 10000, // 增加原生超时防御，防止 500 时挂死
        connectTimeout: 10000
      };

      httpRequest.request(url, reqOption, (err, data) => {
        try {
          if (hasResult) return; // 如果已经走了解析阶段或超时阶段，直接拦截

          // 防崩核心 1：异常拦截，不需要单独 resolve，靠下面的 finally 收尾
          if (err) {
            res.code = err.code;
            let errMsg = err?.message ?? "";
            res.msg = `接口响应失败：` + errMsg;
            BYLog.error(TAG + errMsg);
            // resolve(res);
            return;
          }

          // 防崩核心 2：全面兜底 data 为空
          if (!data) {
            res.code = ADV_ERR_NET_FAILED;
            res.msg = "Http 请求返回的 data 对象为空";
            // resolve(res);
            return;
          }

          res.code = data.responseCode;
          // 防崩核心 3：非 200 拦截
          if (data.responseCode !== 200) {
            res.msg = "http 请求responseCode 非200， responseCode = " + data.responseCode;
            BYLog.error(TAG + `request error, url: ${url}`);
            // resolve(res);
            return;
          }

          // ===== 以下为 200 成功数据解析 =====
          BYLog.debug(TAG + `request success`);
          if (method == http.RequestMethod.POST) {
            BYLog.debug(TAG + `request success, url: ${url}, result: ${JSON.stringify(data.result)}`);
          }

          if (data.resultType === http.HttpDataType.STRING) {
            res.msg = data.result as string;
          } else if (data.resultType === http.HttpDataType.OBJECT) {
            // 🌟 如果已经是 OBJECT 类型，直接赋值给普通的数据载体 data
            res.data = data.result as Object;
            res.msg = "获取 Object 成功";
          } else {
            res.code = ADV_ERR_NET_UNSUPPORT_TYPE;
            res.msg = `UnSupport data type: ${data.resultType}`;
          }

        } catch (e) {
          BYLog.printE(e);
          res.code = ADV_ERR_NET_EXCEPTION;
          res.msg = `请求解析阶段发生 exception: ${e?.message ?? ''}`;
        } finally {
          //debugger // ？？？断点调试时开启，否则断点进不来
          BYLog.debug(TAG + 'request enter finally')
          hasResult = true;
          if (httpRequest) {
            httpRequest.destroy();
          }
          resolve(res);
        }
      });
    } catch (e) {
      res.code = ADV_ERR_NET_EXCEPTION;
      res.msg = `请求发起阶段发生 exception: ${e?.message ?? ''}`;
      hasResult = true;
      if (httpRequest) {
        httpRequest.destroy();
      }
      resolve(res);
    }
  });
}

async function postUploadRequest(url: string, body: string | ArrayBuffer, contentType: string,
  timeout: number): Promise<Object> {
  let request: http.HttpRequest | undefined
  let response: http.HttpResponse
  try {
    request = http.createHttp()
    const headers: Record<string, string> = { 'Content-Type': contentType }
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      extraData: body,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: timeout,
      readTimeout: timeout
    }
    response = await request.request(url, options)
  } catch (error) {
    const failure = error as BusinessError
    return Promise.reject(new AdvanceError(failure.code ?? ADV_ERR_NET_FAILED, failure.message))
  } finally {
    try {
      request?.destroy()
    } catch (error) {
      BYLog.printE(error)
    }
  }

  if (response.responseCode < 200 || response.responseCode >= 300) {
    return Promise.reject(new AdvanceError(response.responseCode, '上传请求失败'))
  }
  const result = typeof response.result === 'string' ? parseJsonObject(response.result) : undefined
  if (result) {
    return result
  }
  return Promise.reject(new AdvanceError(ADV_ERR_NET_UNSUPPORT_TYPE, '上传响应格式错误'))
}

function parseJsonObject(body: string): Object | undefined {
  try {
    const result = JSON.parse(body) as Object
    if (result && typeof result === 'object' && !Array.isArray(result)) {
      return result
    }
  } catch (_) {
    // 调用方根据响应类型返回对应错误。
  }
  return undefined
}

function getBaseUrl(): string {
  let bUrl = baseUrl
  try {
    let useHttps = AdvanceSetting.get().useHttps
    if (useHttps) {
      bUrl = baseUrlHttps
    }
  } catch (e) {
    BYLog.printE(e)
  }
  return bUrl
}
