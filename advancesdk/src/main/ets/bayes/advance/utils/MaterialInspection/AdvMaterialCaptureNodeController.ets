import { FrameNode, NodeController, UIContext } from '@kit.ArkUI'
import { BYCustomNodeController } from '../../../basic/component/BYCustomNodeController'
import { BYUtil } from '../../../basic/BYUtil'
import { AdvMaterialCaptureComponent } from './AdvMaterialSnapshot'

interface MaterialCaptureNode {
  controller: NodeController
  componentId: string
}

@Builder
function buildMaterialCaptureNode(params: MaterialCaptureNode) {
  NodeContainer(params.controller)
    .id(params.componentId)
}

/** 挂载渠道广告控制器并记录容器的截图位置。 */
export class AdvMaterialCaptureNodeController extends BYCustomNodeController<MaterialCaptureNode> {
  readonly adController: NodeController
  private readonly componentId: string
  private uiContext?: UIContext

  constructor(adController: NodeController) {
    const componentId = 'advance-material-' + BYUtil.getReqID()
    super(wrapBuilder(buildMaterialCaptureNode), { controller: adController, componentId })
    this.adController = adController
    this.componentId = componentId
  }

  override makeNode(uiContext: UIContext): FrameNode | null {
    this.uiContext = uiContext
    return super.makeNode(uiContext)
  }

  aboutToDisappear(): void {
    this.uiContext = undefined
  }

  getCaptureComponent(): AdvMaterialCaptureComponent | undefined {
    if (!this.uiContext) {
      return undefined
    }
    return { uiContext: this.uiContext, componentId: this.componentId }
  }
}
