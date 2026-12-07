import { NodeController } from '@kit.ArkUI';
import { AdvMaterialCaptureComponent } from '../../utils/MaterialInspection/AdvMaterialSnapshot';

export interface AdvanceRenderFeedAdWrapper {

  getTitle(): string;

  getDescription(): string;

  getButtonText(): string;

  getIconUrl(): string;

  getImageUrlList(): string[] ;

  isVideoAd(): boolean;

  getAdLogoView(): NodeController | undefined;

  // 视频组件
  getAdComponent(): NodeController | undefined;

  /**
   * 注册广告根容器
   * 注册交互事件，包括曝光和点击等操作 (csj、gdt)
   */
  registerViewForInteraction(uiContext: UIContext, rootViewId: string, clickableViewIds:string[]): void;

  // 控件点击监听 (ks、mercury)
  getClickHandler(): (event: ClickEvent) => void;

  // 获取可⻅区域监听数组
  getVisibleAreaRatios(): number[];

  // 可见区域监听方法，用于SDK内部判断页面展示比例，处理广告曝光&视频播放等
  getVisibleAreaChangeListener(): (isVisible: boolean, currentRatio: number) => void;

}

const renderFeedCaptureComponents = new WeakMap<AdvanceRenderFeedAdWrapper, AdvMaterialCaptureComponent>()

/** 在交互注册时记录自渲染广告的根容器，供素材巡检使用。 */
export function registerRenderFeedRootView(wrapper: AdvanceRenderFeedAdWrapper, uiContext: UIContext, rootViewId: string): void {
  if (!rootViewId) {
    renderFeedCaptureComponents.delete(wrapper)
    return
  }
  renderFeedCaptureComponents.set(wrapper, { uiContext, componentId: rootViewId })
}

export function getRenderFeedCaptureComponent(wrapper: AdvanceRenderFeedAdWrapper): AdvMaterialCaptureComponent | undefined {
  return renderFeedCaptureComponents.get(wrapper)
}
