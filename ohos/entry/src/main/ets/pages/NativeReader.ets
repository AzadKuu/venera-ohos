import { ImageKnifeComponent, ImageKnifeView, ImageKnifeOption } from '@ohos/imageknifepro';
import { AiSuperResolutionHelper } from '../utils/AiSuperResolutionHelper';
import { Log } from '@ohos/flutter_ohos';
import EntryAbility from '../entryability/EntryAbility';
import image from '@ohos.multimedia.image';
import promptAction from '@ohos.promptAction';
import router from '@ohos.router';
import display from '@ohos.display';
import window from '@ohos.window';
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import inputConsumer from '@ohos.multimodalInput.inputConsumer';
import { KeyCode } from '@ohos.multimodalInput.keyCode';
import { KeyEvent as InputKeyEvent } from '@ohos.multimodalInput.keyEvent';

const TAG = "NativeReader";

@Entry
@Component
struct NativeReader {
  @State currentIndex: number = 0;
  @State showUI: boolean = true;
  @State pageOptions: ImageKnifeOption[] = [];
  @State windowWidthVp: number = 0;
  @State windowHeightVp: number = 0;
  // 安全区域高度：通过 @StorageLink 从 AppStorage 读取初始值（由 EntryAbility 设置），
  // 同时在 loadWindowSize 中通过 getWindowAvoidArea 动态更新，确保始终准确。
  @StorageLink('topSafeHeight') statusBarHeightVp: number = 0;
  @StorageLink('bottomSafeHeight') bottomStatusBarHeightVp: number = 0;
  @State zoomScale: number = 1.0;
  // 画廊模式双击缩放的目标页索引（-1 表示未缩放），只对当前页生效，翻页时复位。
  @State galleryZoomedPage: number = -1;
  // 在线模式每页状态：0=加载中 1=已加载 2=失败。数组整体替换以触发刷新。
  @State pageStates: number[] = [];

  private images: string[] = [];
  private title: string = '';
  private chapter: number = 1;
  private totalChapters: number = 1;
  private canPrev: boolean = false;
  private canNext: boolean = false;
  // 阅读器来源：'local' 本地漫画，'online' 在线漫画（Dart 取字节 + ArkTS 渲染）。
  private sourceType: string = 'local';
  // 在线模式图片落盘目录与进行中的请求集合。
  private onlineCacheDir: string = '';
  // 在线模式每页已落盘的文件路径（空串表示尚未就绪）。用系统 Image 直接读，
  // 不走 ImageKnife：在 Scroll+ForEach 里 ImageKnife 的刷新不可靠。
  private onlinePaths: string[] = [];
  private onlineLoading: Set<number> = new Set();
  // 章节标题列表（目录用）。在线模式来自 Dart 传参，本地模式用「第 N 话」占位。
  private chapters: string[] = [];
  @State showChapterList: boolean = false;
  @State savingImage: boolean = false;
  // 切章防抖锁：末页连续点击/滚动会触发多次 requestChapterChange，
  // 加锁避免 Dart 侧并发加载、多次 replaceUrl 竞态。
  private chapterChangeLock: boolean = false;
  private enableAiSuperResolution: boolean = false;
  private readerMode: string = 'galleryLeftToRight';
  private limitImageWidth: boolean = true;
  private swiperController: SwiperController = new SwiperController();
  private scroller: Scroller = new Scroller();
  private superResolvedMaps: Map<number, image.PixelMap> = new Map();
  private superResolvedPages: Set<number> = new Set();
  private winInstance: window.Window | null = null;
  @State pageHeights: number[] = [];
  // 锚点补偿：视口顶部所在页（anchorIndex）+ 相对该页顶部的偏移（anchorOffset，vp）。
  // 某页高度被修正后，用它们重算滚动位置，保证阅读位置不跳。
  private anchorIndex: number = 0;
  private anchorOffset: number = 0;
  private anchorCompensationPending: boolean = false;
  // 进度回传防抖：翻页后延迟上报，最后一页 / 退出时立即 flush。
  private progressTimer: number = -1;
  private pendingPage: number = -1;
  // 音量键回调：inputConsumer.off 必须传同一个函数引用，保存下来避免退订失败。
  private volumeUpCallback: ((event: InputKeyEvent) => void) | null = null;
  private volumeDownCallback: ((event: InputKeyEvent) => void) | null = null;

  private isGallery(): boolean {
    return this.readerMode.startsWith('gallery');
  }

  private isVertical(): boolean {
    return this.readerMode === 'galleryTopToBottom' ||
      this.readerMode === 'continuousTopToBottom';
  }

  private isRightToLeft(): boolean {
    return this.readerMode === 'galleryRightToLeft' ||
      this.readerMode === 'continuousRightToLeft';
  }

  private isOnline(): boolean {
    return this.sourceType === 'online';
  }

  private displayPage(): number {
    if (this.isRightToLeft()) {
      return this.images.length - this.currentIndex;
    }
    return this.currentIndex + 1;
  }

  // 占位高度：当前渲染宽度 × 1.4（A4 比例）与视口高度取较大值，保证占位可见且可滚动。
  private getPlaceholderHeight(): number {
    const renderWidth = this.getContinuousRenderWidth();
    const byRatio = renderWidth > 0 ? renderWidth * 1.4 : 0;
    const viewport = this.windowHeightVp > 0 ? this.windowHeightVp : 0;
    const h = Math.max(byRatio, viewport);
    return h > 0 ? h : 800;
  }

  // 某页用于滚动定位/渲染的有效高度：已测量用真实值，否则退回占位高度（不塌陷）。
  private effectivePageHeight(index: number): number {
    if (index >= 0 && index < this.pageHeights.length) {
      const h = this.pageHeights[index];
      if (h > 0) return h;
    }
    return this.getPlaceholderHeight();
  }

  // 更新锚点：视口顶部落在哪一页、相对该页顶部的偏移。
  private updateAnchor(yOffset: number): void {
    const y = Math.max(0, yOffset);
    if (this.pageHeights.length <= 0) return;
    let top = 0;
    for (let i = 0; i < this.pageHeights.length; i++) {
      const h = this.effectivePageHeight(i);
      if (y < top + h || i === this.pageHeights.length - 1) {
        this.anchorIndex = i;
        this.anchorOffset = y - top;
        return;
      }
      top += h;
    }
  }

  // 写入某一页的真实高度并触发 UI 刷新；若该页在当前锚点之前（含），需要补偿滚动位置。
  private setPageHeight(index: number, height: number): void {
    if (index < 0 || index >= this.pageHeights.length) return;
    const old = this.pageHeights[index];
    if (Math.abs(old - height) < 0.5) return;
    const next = this.pageHeights.slice();
    next[index] = height;
    this.pageHeights = next;
    if (index <= this.anchorIndex) {
      this.scheduleAnchorCompensation();
    }
  }

  // 同一帧内多页修正只滚动一次：合并到下一个宏任务统一处理，避免抖动。
  private scheduleAnchorCompensation(): void {
    if (this.anchorCompensationPending) return;
    this.anchorCompensationPending = true;
    setTimeout(() => {
      this.anchorCompensationPending = false;
      this.applyAnchorCompensation();
    }, 0);
  }

  // 按锚点重算绝对滚动位置并立刻（无动画）滚动。
  private applyAnchorCompensation(): void {
    const y = this.computeAnchorY();
    this.scroller.scrollTo({ xOffset: 0, yOffset: y, animation: false });
  }

  // newY = sum(pageHeights[0..anchorIndex-1]) + anchorOffset
  private computeAnchorY(): number {
    let y = 0;
    const count = Math.min(this.anchorIndex, this.pageHeights.length);
    for (let i = 0; i < count; i++) {
      y += this.effectivePageHeight(i);
    }
    return y + this.anchorOffset;
  }

  // 定位当前页后：超分预加载、在线邻页 ±1 预取、滚动方向 +2 预取、回传进度。
  private applyCurrentPage(index: number): void {
    if (this.currentIndex !== index) {
      this.currentIndex = index;
    }
    this.preloadSuperResolve(index);
    if (this.isOnline()) {
      this.requestOnlineNeighbors(index);
      this.prefetchOnlineAhead(index);
    }
    this.reportProgress();
  }

  // 滚动方向预取：当前页 +2，总数不超过 4 个并发。
  private prefetchOnlineAhead(index: number): void {
    if (!this.isOnline()) return;
    if (this.onlineLoading.size >= 4) return;
    this.loadOnlineImage(index + 2);
  }

  // 垂直连续模式：根据滚动偏移量累计各页高度，定位当前显示页。
  private updateCurrentPageByScroll(yOffset: number) {
    if (yOffset < 0) return;
    let accumulated = 0;
    for (let i = 0; i < this.pageHeights.length; i++) {
      accumulated += this.effectivePageHeight(i);
      // 当前页中点落在 [accumulated - h, accumulated) 区间内即视为当前页
      const centerY = yOffset + this.windowHeightVp / 2;
      if (centerY < accumulated) {
        this.applyCurrentPage(i);
        return;
      }
    }
    // 滚到底部时定位到最后一页
    if (this.pageHeights.length > 0) {
      this.applyCurrentPage(this.pageHeights.length - 1);
    }
  }

  // 翻页后回传阅读进度（1-based 真实页码）给 Dart 侧，带 400ms 防抖。
  // 最后一页立即 flush，避免用户读完直接退出时进度丢失。
  private reportProgress() {
    if (this.images.length <= 0) return;
    const page = this.displayPage();
    const total = this.images.length;
    if (page < 1 || page > total) return;
    this.pendingPage = page;
    if (this.progressTimer >= 0) {
      clearTimeout(this.progressTimer);
    }
    if (page >= total) {
      this.flushProgress();
    } else {
      this.progressTimer = setTimeout(() => {
        this.progressTimer = -1;
        this.flushProgress();
      }, 400);
    }
  }

  // 立即上报待回传的进度（清掉防抖定时器）。
  private flushProgress() {
    if (this.progressTimer >= 0) {
      clearTimeout(this.progressTimer);
      this.progressTimer = -1;
    }
    if (this.pendingPage <= 0) return;
    if (this.isOnline()) {
      EntryAbility.reportOnlineProgress(this.pendingPage, this.images.length, this.chapter);
    } else {
      EntryAbility.reportReaderProgress(this.pendingPage, this.images.length);
    }
    this.pendingPage = -1;
  }

  // 音量键翻页（与 Flutter 侧语义一致）：
  // dir = 1 下一页，dir = -1 上一页；RTL 模式下 currentIndex 与阅读顺序相反，方向取反。
  private stepPage(dir: number): void {
    const count = this.images.length;
    Log.w(TAG, `stepPage dir=${dir}, currentIndex=${this.currentIndex}, count=${count}, vertical=${this.isVertical()}, gallery=${this.isGallery()}`);
    if (count <= 0) return;
    const indexDelta = this.isRightToLeft() ? -dir : dir;
    const target = this.currentIndex + indexDelta;
    if (target < 0 || target >= count) {
      // 已在边界：请求切章（dir 即阅读方向的 delta，RTL 下自动取反后仍正确）。
      this.requestChapterChange(dir);
      return;
    }
    if (this.isGallery()) {
      // Swiper 翻页：changeIndex 会触发 onChange，进而更新 currentIndex 并上报进度。
      this.swiperController.changeIndex(target, true);
    } else if (this.isVertical()) {
      // 垂直连续模式：滚到目标页顶部，onScroll 会用绝对偏移反推页码并上报进度。
      this.scrollToPage(target, true);
    } else {
      // 横向连续模式（RTL）：按索引滚动，onScrollIndex 会更新 currentIndex 并上报进度。
      this.scroller.scrollToIndex(target, true);
    }
  }

  private nextPage(): void {
    this.stepPage(1);
  }

  private prevPage(): void {
    this.stepPage(-1);
  }

  // 末页/首页继续翻页（或连续模式滚到底）时请求切章。
  // delta = 1 下一话，delta = -1 上一话。边界（无上/下一话）时轻提示并保持原地。
  private requestChapterChange(delta: number): void {
    if (this.chapterChangeLock) return;
    // 先 flush 进度，确保旧话最后一页的 onProgress 在切章前送达 Dart 侧，
    // 避免被新话的 handler 收到而把进度写错章节。
    this.flushProgress();
    if (delta > 0) {
      if (!this.canNext) {
        this.showNoMoreChapterToast(true);
        return;
      }
    } else if (delta < 0) {
      if (!this.canPrev) {
        this.showNoMoreChapterToast(false);
        return;
      }
    } else {
      return;
    }
    this.chapterChangeLock = true;
    if (this.isOnline()) {
      EntryAbility.reportOnlineChapterChange(this.chapter + delta);
    } else {
      EntryAbility.reportChapterChange(delta);
    }
    // 若 Dart 侧加载失败未 replace 页面，1s 后解锁允许重试。
    setTimeout(() => {
      this.chapterChangeLock = false;
    }, 1000);
  }

  // 目录跳章：按绝对章号切换。在线模式直接回传目标章号；本地模式回传增量
  // （Dart 侧本地实现是 targetEp + delta，所以传差值等价于绝对跳章）。
  private jumpToChapter(targetEp: number): void {
    this.showChapterList = false;
    if (targetEp < 1 || targetEp > this.totalChapters) return;
    if (targetEp === this.chapter) {
      promptAction.showToast({ message: `已经在第${targetEp}话`, duration: 1500 });
      return;
    }
    if (this.chapterChangeLock) return;
    this.flushProgress();
    this.chapterChangeLock = true;
    if (this.isOnline()) {
      EntryAbility.reportOnlineChapterChange(targetEp);
    } else {
      EntryAbility.reportChapterChange(targetEp - this.chapter);
    }
    setTimeout(() => {
      this.chapterChangeLock = false;
    }, 1500);
  }

  // 保存当前页到系统相册（复用 venera/media 通道里已验证的 showAssetsCreationDialog 链路）。
  private async saveCurrentImage(): Promise<void> {
    if (this.savingImage) return;
    const index = this.currentIndex;
    let path = '';
    if (this.isOnline()) {
      path = (index >= 0 && index < this.onlinePaths.length) ? this.onlinePaths[index] : '';
      if (path.length === 0) {
        this.loadOnlineImage(index);
        promptAction.showToast({ message: '图片还没加载好，稍后再试', duration: 2000 });
        return;
      }
    } else {
      const raw = (index >= 0 && index < this.images.length) ? this.images[index] : '';
      path = this.normalizePath(raw);
      if (path.startsWith('file://')) {
        path = path.substring(7);
      }
    }
    if (path.length === 0) {
      promptAction.showToast({ message: '当前页没有可保存的图片', duration: 2000 });
      return;
    }
    this.savingImage = true;
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const lower = path.toLowerCase();
      const ext = lower.endsWith('.png') ? 'png' : (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) ? 'jpg' : 'webp';
      const name = `venera_${this.chapter}_${index + 1}.${ext}`;
      const ok = await EntryAbility.saveImageToGallery(context, path, name);
      promptAction.showToast({ message: ok ? '已保存到相册' : '已取消', duration: 2000 });
    } catch (e) {
      Log.e(TAG, `saveCurrentImage failed: ${JSON.stringify(e)}`);
      promptAction.showToast({ message: '保存失败', duration: 2000 });
    } finally {
      this.savingImage = false;
    }
  }

  private showNoMoreChapterToast(isNext: boolean): void {
    try {
      promptAction.showToast({
        message: isNext ? '没有下一话了' : '没有上一话了',
        duration: 2000
      });
    } catch (e) {
      Log.e(TAG, "showNoMoreChapterToast failed: " + JSON.stringify(e));
    }
  }

  // 连续模式：滚动到达底部边缘（即最后一页底部）时请求下一话。
  private onContinuousBottomReached(): void {
    this.requestChapterChange(1);
  }

  // 订阅音量键翻页（KEYCODE_VOLUME_UP=16 上一页，KEYCODE_VOLUME_DOWN=17 下一页）。
  // 订阅期间系统音量键会被应用接管，页面消失时必须用同一个函数引用 off，
  // 否则音量键会被永久拦截，回到 Flutter 界面后音量调节失效。
  private startVolumeListen(): void {
    if (this.volumeUpCallback != null) {
      return;
    }
    const upCallback = (event: InputKeyEvent): void => {
      this.prevPage();
    };
    const downCallback = (event: InputKeyEvent): void => {
      this.nextPage();
    };
    try {
      // action: 1 = 只订阅按下事件；isRepeat: false 避免长按时连续翻页失控。
      const upOptions: inputConsumer.KeyPressedConfig = {
        key: KeyCode.KEYCODE_VOLUME_UP,
        action: 1,
        isRepeat: false
      };
      const downOptions: inputConsumer.KeyPressedConfig = {
        key: KeyCode.KEYCODE_VOLUME_DOWN,
        action: 1,
        isRepeat: false
      };
      inputConsumer.on('keyPressed', upOptions, upCallback);
      inputConsumer.on('keyPressed', downOptions, downCallback);
      this.volumeUpCallback = upCallback;
      this.volumeDownCallback = downCallback;
      Log.i(TAG, "volume key listener started");
    } catch (e) {
      Log.e(TAG, "volume key listen failed: " + JSON.stringify(e));
    }
  }

  // 退订音量键，把按键交还给系统（音量调节恢复）。
  private stopVolumeListen(): void {
    const up = this.volumeUpCallback;
    const down = this.volumeDownCallback;
    this.volumeUpCallback = null;
    this.volumeDownCallback = null;
    try {
      if (up != null) {
        inputConsumer.off('keyPressed', up);
      }
    } catch (e) {
      Log.e(TAG, "volume up unsubscribe failed: " + JSON.stringify(e));
    }
    try {
      if (down != null) {
        inputConsumer.off('keyPressed', down);
      }
    } catch (e) {
      Log.e(TAG, "volume down unsubscribe failed: " + JSON.stringify(e));
    }
    Log.i(TAG, "volume key listener stopped");
  }

  onBackPress(): boolean {
    router.back();
    return true;
  }

  aboutToAppear() {
    const params = router.getParams() as Record<string, Object>;
    if (params) {
      this.sourceType = (params['sourceType'] as string) ?? 'local';
      this.chapter = (params['chapter'] as number) ?? 1;
      this.readerMode = (params['readerMode'] as string) ?? 'galleryLeftToRight';
      this.limitImageWidth = (params['limitImageWidth'] as boolean) ?? true;
      this.enableAiSuperResolution = (params['enableAiSuperResolution'] as boolean) ?? false;
      if (this.isOnline()) {
        const total = (params['total'] as number) ?? 0;
        const chapters = (params['chapters'] as string[]) ?? [];
        this.title = (params['name'] as string) ?? '';
        this.totalChapters = chapters.length;
        this.canPrev = this.chapter > 1;
        this.canNext = this.chapter < this.totalChapters;
        this.images = new Array(total).fill('');
        this.chapters = chapters;
        Log.w(TAG, `chapters init: count=${this.chapters.length}, current=${this.chapter}, total=${this.totalChapters}, canPrev=${this.canPrev}, canNext=${this.canNext}`);
      } else {
        this.images = (params['images'] as string[]) ?? [];
        this.title = (params['title'] as string) ?? '';
        this.totalChapters = (params['totalChapters'] as number) ?? 1;
        this.canPrev = (params['canPrev'] as boolean) ?? false;
        this.canNext = (params['canNext'] as boolean) ?? false;
        const locale = new Array<string>(Math.max(0, this.totalChapters));
        for (let i = 0; i < locale.length; i++) {
          locale[i] = `第${i + 1}话`;
        }
        this.chapters = locale;
      }
      let initialPage = (params['initialPage'] as number) ?? 0;
      if (this.isRightToLeft()) {
        this.images = this.images.reverse();
        initialPage = this.images.length - 1 - initialPage;
      }
      this.currentIndex = Math.max(0, Math.min(initialPage, this.images.length - 1));
    }
    Log.i(TAG, `aboutToAppear: ${this.images.length} images, page=${this.currentIndex}, mode=${this.readerMode}, sourceType=${this.sourceType}`);

    if (this.isOnline()) {
      this.initOnlineCacheDir();
      this.pageOptions = this.images.map((path: string) => {
        const opt = new ImageKnifeOption();
        opt.loadSrc = '';
        opt.objectFit = ImageFit.Contain;
        return opt;
      });
      this.pageStates = new Array(this.images.length).fill(0);
      this.onlinePaths = new Array(this.images.length).fill('');
    } else {
      this.pageOptions = this.images.map((path: string) => {
        const opt = new ImageKnifeOption();
        opt.loadSrc = this.normalizePath(path);
        opt.objectFit = ImageFit.Contain;
        return opt;
      });
    }

    this.preloadSuperResolve(this.currentIndex);
    this.requestOnlineNeighbors(this.currentIndex);
    this.loadWindowSize();
    this.startVolumeListen();
    // 垂直连续模式必须自己滚到历史页：Scroll 不会因为 currentIndex 自动定位。
    // 放到下一帧执行，此时 Scroller 已和 Scroll 绑定，否则 scrollTo 会被忽略（currentOffset 恒为 0）。
    if (this.isVertical() && this.currentIndex > 0) {
      setTimeout(() => {
        this.scrollToPage(this.currentIndex, false);
      }, 100);
    }
  }

  // 滚到指定页顶部（按有效高度累加，未加载的页用占位高度）。
  private scrollToPage(index: number, animation: boolean): void {
    if (index < 0 || index >= this.images.length) return;
    let y = 0;
    for (let i = 0; i < index; i++) {
      y += this.effectivePageHeight(i);
    }
    this.scroller.scrollTo({ xOffset: 0, yOffset: y, animation: animation });
  }

  // 初始化在线模式图片落盘目录（cacheDir/venera_online）。
  private initOnlineCacheDir(): void {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      this.onlineCacheDir = context.cacheDir + '/venera_online';
      try {
        // 递归创建：cacheDir 一定存在，但子目录可能还没建过。
        fs.mkdirSync(this.onlineCacheDir, true);
      } catch (e) {
        // 已存在时返回 13900001（EEXIST），属于正常情况。
        Log.w(TAG, "mkdir online cache dir returned: " + JSON.stringify(e));
      }
      const stat = fs.statSync(this.onlineCacheDir);
      Log.w(TAG, "online cache dir ready, isDirectory=" + stat.isDirectory());
    } catch (e) {
      Log.e(TAG, "initOnlineCacheDir failed: " + JSON.stringify(e) + ", path=" + this.onlineCacheDir);
    }
  }

  // 把展示索引映射回原始 imageKeys 索引（RTL 下 images 已反转）。
  private originalIndex(displayIndex: number): number {
    if (this.isRightToLeft()) {
      return this.images.length - 1 - displayIndex;
    }
    return displayIndex;
  }

  // 请求当前页 ±1 的在线图片。
  private requestOnlineNeighbors(index: number): void {
    if (!this.isOnline()) return;
    this.loadOnlineImage(index);
    this.loadOnlineImage(index - 1);
    this.loadOnlineImage(index + 1);
  }

  private isPageLoaded(index: number): boolean {
    return !this.isOnline() || this.pageStates[index] === 1;
  }

  private isPageError(index: number): boolean {
    return this.isOnline() && this.pageStates[index] === 2;
  }

  private setOnlinePageState(index: number, state: number): void {
    if (!this.isOnline()) return;
    if (index < 0 || index >= this.pageStates.length) return;
    const next = this.pageStates.slice();
    next[index] = state;
    this.pageStates = next;
  }

  // 加载单张在线图片：getImage -> 落盘 -> 更新 ImageKnifeOption。
  private loadOnlineImage(index: number): void {
    if (!this.isOnline()) return;
    if (index < 0 || index >= this.pageStates.length) return;
    if (this.pageStates[index] === 1) return;
    if (this.onlineLoading.has(index)) return;
    this.onlineLoading.add(index);
    this.setOnlinePageState(index, 0);
    const originalIdx = this.originalIndex(index);
    EntryAbility.requestOnlineImage(originalIdx, this.chapter, (bytes: Uint8Array) => {
      this.onlineLoading.delete(index);
      this.saveOnlineImage(index, bytes);
    }, () => {
      this.onlineLoading.delete(index);
      this.setOnlinePageState(index, 2);
    });
  }

  // 把图片字节写到 cacheDir/venera_online/<index>.img，再交给 ImageKnife 加载。
  private saveOnlineImage(index: number, bytes: Uint8Array): void {
    try {
      if (bytes.byteLength <= 0) {
        Log.w(TAG, `saveOnlineImage empty bytes index=${index}`);
        this.setOnlinePageState(index, 2);
        return;
      }
      const path = this.onlineCacheDir + '/' + index + '.img';
      // Uint8Array 可能是更大 buffer 的视图，必须只写自己的区间，否则会写入脏数据。
      const buf: ArrayBuffer = (bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength)
        ? (bytes.buffer as ArrayBuffer)
        : (bytes.slice().buffer as ArrayBuffer);
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, buf);
      fs.closeSync(file);
      const size = fs.statSync(path).size;
      if (size <= 0) {
        Log.w(TAG, `saveOnlineImage wrote 0 bytes index=${index}`);
        this.setOnlinePageState(index, 2);
        return;
      }
      this.onlinePaths[index] = path;
      // 整体替换 pageOptions 数组：配合 ForEach 的 key 变化触发该项重建。
      const nextOptions = this.pageOptions.slice();
      const fresh = new ImageKnifeOption();
      fresh.loadSrc = path;
      fresh.objectFit = ImageFit.Contain;
      nextOptions[index] = fresh;
      this.pageOptions = nextOptions;
      this.setOnlinePageState(index, 1);
      Log.w(TAG, `online image ready index=${index}, mode=${this.readerMode}, online=${this.isOnline()}, state=${this.pageStates[index]}, src=${this.pageOptions[index].loadSrc}`);
      this.correctPageHeightFromImage(index, path);
    } catch (e) {
      Log.e(TAG, `saveOnlineImage fail index=${index}, bytes=${bytes.byteLength}: ${JSON.stringify(e)}`);
      this.setOnlinePageState(index, 2);
    }
  }

  // 图片落盘后解码取真实宽高，修正该页高度（垂直连续模式）；解码失败保留占位高度 + 错误占位。
  private async correctPageHeightFromImage(index: number, path: string): Promise<void> {
    if (this.readerMode !== 'continuousTopToBottom') return;
    try {
      const source = image.createImageSource(path);
      const info = await source.getImageInfo();
      const renderWidth = this.getContinuousRenderWidth();
      if (info.size.width > 0 && info.size.height > 0 && renderWidth > 0) {
        const realHeight = renderWidth * info.size.height / info.size.width;
        this.setPageHeight(index, realHeight);
      }
      source.release();
    } catch (e) {
      Log.e(TAG, `correctPageHeightFromImage fail index=${index}: ${JSON.stringify(e)}`);
    }
  }

  // 失败占位点击重试。
  private retryOnlineImage(index: number): void {
    if (!this.isOnline()) return;
    this.setOnlinePageState(index, 0);
    this.loadOnlineImage(index);
  }

  // 预计算每页在垂直连续模式下的实际高度（vp），用于滚动时定位当前页。
  private async computePageHeights() {
    if (this.isOnline()) {
      // 在线模式：先用稳定占位高度初始化，图片解码后再修正为真实高度（见 correctPageHeightFromImage）。
      const placeholder = this.getPlaceholderHeight();
      this.pageHeights = new Array(this.images.length).fill(placeholder);
      return;
    }
    this.pageHeights = new Array(this.images.length).fill(0);
    const renderWidth = this.getContinuousRenderWidth();
    for (let i = 0; i < this.images.length; i++) {
      try {
        const source = image.createImageSource(this.normalizePath(this.images[i]));
        const info = await source.getImageInfo();
        if (info.size.width > 0 && info.size.height > 0) {
          this.pageHeights[i] = renderWidth * info.size.height / info.size.width;
        }
        source.release();
      } catch (e) {
        Log.e(TAG, `computePageHeights fail index=${i}: ${JSON.stringify(e)}`);
      }
    }
  }

  // 垂直连续模式下图片实际渲染宽度（vp）。
  private getContinuousRenderWidth(): number {
    return this.getLimitedImageWidth();
  }

  private normalizePath(path: string): string {
    if (path.startsWith('file://')) {
      return path.substring(7);
    }
    return path;
  }

  private async loadWindowSize() {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const win = await window.getLastWindow(context);
      this.winInstance = win;
      const props = win.getWindowProperties();
      this.windowWidthVp = px2vp(props.windowRect.width);
      this.windowHeightVp = px2vp(props.windowRect.height);
      // 通过系统避让区域获取安全区域高度：无论窗口是否沉浸式全屏，
      // topRect/bottomRect.height 都能正确返回系统 UI 区域高度（px）。
      this.updateSafeAreaHeights(win);
      win.on('windowSizeChange', (size: window.Size) => {
        this.windowWidthVp = px2vp(size.width);
        this.windowHeightVp = px2vp(size.height);
      });
      // 安全区域变化（如状态栏显示/隐藏、横竖屏切换）时重新计算高度。
      win.on('avoidAreaChange', (options: window.AvoidAreaOptions) => {
        if (options.type === window.AvoidAreaType.TYPE_SYSTEM ||
            options.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          this.updateSafeAreaHeights(win);
        }
      });
      // 窗口尺寸确定后，预计算垂直连续模式每页高度（依赖窗口宽度）。
      this.computePageHeights();
    } catch (e) {
      try {
        const info = display.getDefaultDisplaySync();
        this.windowWidthVp = px2vp(info.width);
        this.windowHeightVp = px2vp(info.height);
        // 兜底：用屏幕高度减去窗口高度估算状态栏高度。
        this.statusBarHeightVp = Math.max(0, px2vp(info.height) - this.windowHeightVp);
        this.computePageHeights();
      } catch (_) {}
    }
  }

  private updateSafeAreaHeights(win: window.Window) {
    try {
      const sysArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      this.statusBarHeightVp = px2vp(sysArea.topRect.height);
    } catch (e) {
      const info = display.getDefaultDisplaySync();
      this.statusBarHeightVp = Math.max(0, px2vp(info.height) - this.windowHeightVp);
    }
    try {
      const navArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      this.bottomStatusBarHeightVp = px2vp(navArea.bottomRect.height);
    } catch (e) {
      this.bottomStatusBarHeightVp = 0;
    }
  }

  // 限制图片宽度：仅在 continuousTopToBottom 模式 + 宽高比 > 0.7 时生效，
  // 限制宽度为窗口高度的 70%，与 Flutter 侧逻辑保持一致。
  // 返回图片渲染宽度（vp），不限制时返回窗口宽度。
  private getLimitedImageWidth(): number {
    if (this.limitImageWidth &&
        this.readerMode === 'continuousTopToBottom' &&
        this.windowWidthVp > 0 && this.windowHeightVp > 0 &&
        this.windowWidthVp / this.windowHeightVp > 0.7) {
      const limitedWidth = this.windowHeightVp * 0.7;
      if (this.windowWidthVp > limitedWidth) {
        return limitedWidth;
      }
    }
    return this.windowWidthVp;
  }

  private async trySuperResolve(pageIndex: number) {
    if (this.isOnline()) return;
    if (!this.enableAiSuperResolution) return;
    if (this.superResolvedPages.has(pageIndex)) return;
    if (pageIndex < 0 || pageIndex >= this.images.length) return;

    this.superResolvedPages.add(pageIndex);
    const filePath = this.normalizePath(this.images[pageIndex]);

    try {
      const pixelMap = await AiSuperResolutionHelper.getInstance().superResolveFile(filePath);
      if (pixelMap == null) return;
      if (pageIndex >= this.images.length) {
        pixelMap.release();
        return;
      }

      this.superResolvedMaps.set(pageIndex, pixelMap);
      // 直接修改现有 ImageKnifeOption 的 loadSrc 属性，而非创建新对象替换数组。
      // ImageKnifeOption 是 @Observed 类，@ObjectLink 会感知属性变化并触发
      // @Watch('watchImageKnifeOption')，调用 nativeNode.updateNativeRoot() 更新显示。
      // 这比创建新数组+新对象更可靠：不依赖 ForEach 对 key 不变子组件的更新行为。
      this.pageOptions[pageIndex].loadSrc = pixelMap;

      Log.i(TAG, `superResolve ok page=${pageIndex}`);
    } catch (e) {
      Log.e(TAG, `trySuperResolve failed: ${JSON.stringify(e)}`);
    }
  }

  private preloadSuperResolve(pageIndex: number) {
    this.trySuperResolve(pageIndex);
    if (pageIndex + 1 < this.images.length) {
      this.trySuperResolve(pageIndex + 1);
    }
  }

  // 画廊模式单击分区：左 30% 上一页、右 30% 下一页、中间 40% 切换工具栏。
  // RTL（galleryRightToLeft）下左右语义取反；galleryTopToBottom 保持原行为（仅切换工具栏）。
  private handleGalleryTap(x: number): void {
    const width = this.windowWidthVp;
    if (width <= 0) {
      this.showUI = !this.showUI;
      return;
    }
    const isLeft = x < width * 0.3;
    const isRight = x > width * 0.7;
    if (this.readerMode === 'galleryLeftToRight') {
      if (isLeft) {
        this.prevPage();
      } else if (isRight) {
        this.nextPage();
      } else {
        this.showUI = !this.showUI;
      }
    } else if (this.readerMode === 'galleryRightToLeft') {
      if (isLeft) {
        this.nextPage();
      } else if (isRight) {
        this.prevPage();
      } else {
        this.showUI = !this.showUI;
      }
    } else {
      this.showUI = !this.showUI;
    }
  }

  // 双击在「适配屏幕」与「放大 2 倍」之间切换；再双击一次复位。
  private toggleGalleryZoom(pageIndex: number): void {
    if (this.galleryZoomedPage === pageIndex) {
      this.galleryZoomedPage = -1;
    } else {
      this.galleryZoomedPage = pageIndex;
    }
  }

  // 只放大被双击的那一页，避免 cachedCount 预渲染的相邻页也被一起放大。
  private galleryScale(index: number): number {
    return index === this.galleryZoomedPage ? 2 : 1;
  }

  @Builder
  OnlineLoading() {
    Column() {
      Text('加载中…')
        .fontSize(14)
        .fontColor('#AAAAAA')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  OnlineError(index: number) {
    Column({ space: 12 }) {
      Text('图片加载失败')
        .fontSize(14)
        .fontColor('#CCCCCC')
      Text('点击重试')
        .fontSize(13)
        .fontColor('#FFFFFF')
        .padding({ left: 20, right: 20, top: 8, bottom: 8 })
        .backgroundColor('#333333')
        .borderRadius(16)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .onClick(() => {
      this.retryOnlineImage(index);
    })
  }

  @Builder
  VerticalPageBody(index: number) {
    if (this.isPageLoaded(index)) {
      if (this.isOnline()) {
        // 在线模式用系统 Image 直接读沙箱文件：字节是我们自己下载落盘的，
        // 不需要 ImageKnife 的网络/缓存能力，而它在 Scroll+ForEach 里刷新不可靠。
        Image('file://' + this.onlinePaths[index])
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Contain)
          .backgroundColor('#000000')
      } else {
        // 本地模式保持原生节点 + 自适应高度，行为与之前一致（零回归）。
        ImageKnifeView({ imageKnifeOption: this.pageOptions[index], adaptable: true })
          .width('100%')
          .backgroundColor('#000000')
      }
    } else if (this.isPageError(index)) {
      this.OnlineError(index)
    } else {
      this.OnlineLoading()
    }
  }

  @Builder
  VerticalContinuousPage(index: number) {
    if (this.isOnline()) {
      Stack() {
        this.VerticalPageBody(index)
      }
      .width(this.getLimitedImageWidth())
      .height(this.effectivePageHeight(index))
      .onClick(() => {
        this.showUI = !this.showUI;
      })
    } else {
      Stack() {
        this.VerticalPageBody(index)
      }
      .width(this.getLimitedImageWidth())
      .onClick(() => {
        this.showUI = !this.showUI;
      })
    }
  }

  @Builder
  GalleryMode() {
    Swiper(this.swiperController) {
      ForEach(this.pageOptions, (opt: ImageKnifeOption, index: number) => {
        Stack() {
          if (this.isPageLoaded(index)) {
            ImageKnifeComponent({ imageKnifeOption: opt })
              .width('100%')
              .height('100%')
              .scale({ x: this.galleryScale(index), y: this.galleryScale(index) })
          } else if (this.isPageError(index)) {
            this.OnlineError(index)
          } else {
            this.OnlineLoading()
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#000000')
        .gesture(
          GestureGroup(GestureMode.Exclusive,
            TapGesture({ count: 2, distanceThreshold: 10 })
              .onAction(() => {
                this.toggleGalleryZoom(index);
              }),
            TapGesture({ count: 1, distanceThreshold: 10 })
              .onAction((event: GestureEvent) => {
                if (event.fingerList.length > 0) {
                  this.handleGalleryTap(event.fingerList[0].localX);
                } else {
                  this.showUI = !this.showUI;
                }
              })
          )
        )
      }, (opt: ImageKnifeOption, index: number) => index.toString())
    }
    .index(this.currentIndex)
    .indicator(false)
    .loop(false)
    .duration(250)
    .cachedCount(this.isOnline() ? 1 : 2)
    .vertical(this.isVertical())
    .onChange((index: number) => {
      this.currentIndex = index;
      this.galleryZoomedPage = -1;
      this.preloadSuperResolve(index);
      this.requestOnlineNeighbors(index);
      this.reportProgress();
    })
    .width('100%')
    .height('100%')
  }

  @Builder
  ContinuousMode() {
    if (this.isVertical()) {
      // 垂直连续模式：使用 Scroll 原生缩放 API（maxZoomScale/enableBouncesZoom），
      // 替代旧的手动 PinchGesture + translate + scale 实现，缩放更流畅、代码更简洁。
      Scroll(this.scroller) {
        Column() {
          ForEach(this.pageOptions, (opt: ImageKnifeOption, index: number) => {
            this.VerticalContinuousPage(index)
          }, (opt: ImageKnifeOption, index: number) =>
            this.isOnline() ? `${index}_${this.pageStates[index]}` : index.toString())
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      .scrollable(ScrollDirection.FREE)
      .maxZoomScale(3.0)
      .minZoomScale(1.0)
      .enableBouncesZoom(true)
      .edgeEffect(EdgeEffect.None)
      .onScrollEdge((side: Edge) => {
        if (side === Edge.Bottom) {
          this.onContinuousBottomReached();
        }
      })
      .onDidZoom((scale: number) => {
        this.zoomScale = scale;
      })
      // onScroll / onDidScroll 回调里的 yOffset 是「每帧滚动增量」而非绝对偏移，
      // 直接拿去和累计页高比较会让 currentIndex 永远停在第一页（历史进度也就写不出去），
      // 因此统一用 Scroller.currentOffset() 的绝对偏移来定位当前页。
      .onScroll((xOffset: number, yOffset: number) => {
        const absY = this.scroller.currentOffset().yOffset;
        this.updateAnchor(absY);
        this.updateCurrentPageByScroll(absY);
      })
      .onDidScroll((xOffset: number, yOffset: number, scrollState: ScrollState) => {
        const absY = this.scroller.currentOffset().yOffset;
        this.updateAnchor(absY);
        this.updateCurrentPageByScroll(absY);
      })
    } else {
      List({ scroller: this.scroller }) {
        ForEach(this.pageOptions, (opt: ImageKnifeOption, index: number) => {
          ListItem() {
            if (this.isPageLoaded(index)) {
              ImageKnifeComponent({ imageKnifeOption: opt })
                .width('100%')
                .backgroundColor('#000000')
                .onClick(() => {
                  this.showUI = !this.showUI;
                })
            } else if (this.isPageError(index)) {
              this.OnlineError(index)
            } else {
              this.OnlineLoading()
            }
          }
        }, (opt: ImageKnifeOption, index: number) => index.toString())
      }
      .width('100%')
      .height('100%')
      .cachedCount(this.isOnline() ? 1 : 2)
      .scrollBar(BarState.Off)
      .listDirection(Axis.Horizontal)
      .onScrollIndex((start: number, end: number, center: number) => {
        this.currentIndex = center;
        this.preloadSuperResolve(center);
        this.requestOnlineNeighbors(center);
        this.reportProgress();
      })
    }
  }

  // ── 悬浮顶部工具栏：毛玻璃半透明背景 + 状态栏避让 ──
  @Builder
  TopBar() {
    Row() {
      SymbolGlyph($r('sys.symbol.chevron_left'))
        .fontSize(24)
        .fontColor(['#FFFFFF'])
        .onClick(() => {
          router.back();
        })

      Column() {
        Text(this.title)
          .fontSize(12)
          .fontColor('rgba(255,255,255,0.7)')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(this.chapterLabel())
          .fontSize(16)
          .fontColor('#FFFFFF')
          .fontWeight(FontWeight.Medium)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: 8 })

      SymbolGlyph($r('sys.symbol.gearshape'))
        .fontSize(22)
        .fontColor(['#FFFFFF'])
        .padding({ left: 8 })
        .onClick(() => {
          // Flutter 设置页只能显示在 Flutter 页面之上，先把原生阅读器页退掉，
          // 再让 Dart 侧 push 设置页；退出阅读器时 aboutToDisappear 会 flush 进度。
          const online = this.isOnline();
          router.back();
          setTimeout(() => {
            EntryAbility.openReaderSettings(online);
          }, 300);
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: this.statusBarHeightVp + 8, bottom: 8 })
    .backgroundColor('rgba(0,0,0,0.5)')
    .backdropBlur(20)
  }

  /// 顶部栏第二行显示的章节名：在线模式优先用章节标题，否则用「第N话」。
  private chapterLabel(): string {
    if (this.isOnline() && this.chapters.length > 0) {
      const i = this.chapter - 1;
      if (i >= 0 && i < this.chapters.length) {
        const name = this.chapters[i];
        if (name.length > 0) {
          return name;
        }
      }
    }
    return `第${this.chapter}话`;
  }

  // ── 悬浮底部工具栏：目录 / 上一章 / 页码 / 下一章 / 存图 ──
  @Builder
  BottomBar() {
    Row() {
      Text('目录')
        .fontSize(13)
        .fontColor('#FFFFFF')
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(6)
        .backgroundColor('rgba(255,255,255,0.14)')
        .onClick(() => {
          this.showChapterList = true;
        })

      Text('上一章')
        .fontSize(13)
        .fontColor(this.canPrev ? '#FFFFFF' : 'rgba(255,255,255,0.35)')
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(6)
        .backgroundColor('rgba(255,255,255,0.14)')
        .margin({ left: 6 })
        .onClick(() => {
          this.requestChapterChange(-1);
        })

      Text(`${this.displayPage()} / ${this.images.length}`)
        .fontSize(14)
        .fontColor('#FFFFFF')
        .textAlign(TextAlign.Center)
        .layoutWeight(1)

      Text('下一章')
        .fontSize(13)
        .fontColor(this.canNext ? '#FFFFFF' : 'rgba(255,255,255,0.35)')
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(6)
        .backgroundColor('rgba(255,255,255,0.14)')
        .onClick(() => {
          this.requestChapterChange(1);
        })

      Text(this.savingImage ? '保存中' : '存图')
        .fontSize(13)
        .fontColor('#FFFFFF')
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(6)
        .backgroundColor('rgba(255,255,255,0.14)')
        .margin({ left: 6 })
        .onClick(() => {
          this.saveCurrentImage();
        })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: this.bottomStatusBarHeightVp + 8 })
    .backgroundColor('rgba(0,0,0,0.5)')
    .backdropBlur(20)
    .justifyContent(FlexAlign.Center)
    .position({ x: 0, y: '100%' })
    .translate({ y: '-100%' })
  }

  // ── 目录面板：底部半屏列表，当前话高亮，点击跳章 ──
  @Builder
  ChapterPanel() {
    Column() {
      Row() {
        Text('目录')
          .fontSize(16)
          .fontColor('#FFFFFF')
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Text('关闭')
          .fontSize(14)
          .fontColor('rgba(255,255,255,0.7)')
          .onClick(() => {
            this.showChapterList = false;
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 8 })

      Scroll() {
        Column() {
          ForEach(this.chapters, (name: string, index: number) => {
            Text(name.length > 0 ? name : `第${index + 1}话`)
              .fontSize(15)
              .fontColor(index + 1 === this.chapter ? '#4FC3F7' : '#FFFFFF')
              .fontWeight(index + 1 === this.chapter ? FontWeight.Bold : FontWeight.Normal)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .padding({ left: 16, right: 16, top: 11, bottom: 11 })
              .onClick(() => {
                this.jumpToChapter(index + 1);
              })
          }, (name: string, index: number) => `${index}_${name}`)
        }
        .width('100%')
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height(520)
    .backgroundColor('rgba(24,24,24,0.96)')
    .borderRadius({ topLeft: 16, topRight: 16 })
    .position({ x: 0, y: '100%' })
    .translate({ y: '-100%' })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.isGallery()) {
        this.GalleryMode()
      } else {
        this.ContinuousMode()
      }

      if (this.showUI) {
        this.TopBar()
      }

      if (this.showUI) {
        this.BottomBar()
      }

      if (this.showChapterList) {
        this.ChapterPanel()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
  }

  aboutToDisappear() {
    // 先退订音量键，避免页面退出后系统音量键仍被拦截。
    this.stopVolumeListen();
    // 退出前立即 flush 一次，确保翻页后 400ms 内退出的进度也能落库。
    this.flushProgress();
    if (this.winInstance != null) {
      try {
        this.winInstance.off('windowSizeChange');
      } catch (_) {}
      try {
        this.winInstance.off('avoidAreaChange');
      } catch (_) {}
    }
    this.superResolvedMaps.forEach((pixelMap: image.PixelMap) => {
      try { pixelMap.release(); } catch (_) {}
    });
    this.superResolvedMaps.clear();
    Log.i(TAG, "aboutToDisappear");
  }
}
