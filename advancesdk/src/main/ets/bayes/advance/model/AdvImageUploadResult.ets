/** 待上传图片。fileName 是带扩展名的文件名，data 是图片的二进制数据。 */
export interface AdvNetworkImageFile {
  readonly data: ArrayBuffer
  readonly fileName: string
}

/** 图片服务返回的批次结果，保留成功 URL 和失败明细。 */
export interface AdvImageUploadResult {
  code: number
  msg?: string
  urls?: string[]
  failed?: Record<string, Object>[]
  success_count?: number
  fail_count?: number
  total?: number
}
