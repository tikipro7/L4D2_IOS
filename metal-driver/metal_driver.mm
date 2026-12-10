// ReXGlue graphics driver that runs the XeniOS Metal renderer. The renderer is built from its own
// sources against the stand-in emulator headers in shim/, and this file is the host behind them.

#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#else
#import <AppKit/AppKit.h>
#endif
#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <filesystem>
#include <memory>
#include <mutex>
#include <span>
#include <stop_token>
#include <string>
#include <thread>
#include <vector>

#include <rex/driver.h>
#include <rex/driver_context.h>
#include <rex/driver_module.h>
#include <rex/driver_registration.h>
#include <rex/gpu/graphics_driver.h>
#include <rex/gpu/graphics_system.h>
#include <rex/gpu/xenos_graphics_driver.h>
#include <rex/guest.h>
#include <rex/logging/log_category.h>
#include <rex/module.h>

#include "xenia/base/logging.h"
#include "xenia/base/mutex.h"
#include "xenia/gpu/command_processor.h"
#include "xenia/base/clock.h"
#include "xenia/gpu/metal/metal_compile_activity.h"
#include "xenia/gpu/metal/metal_graphics_system.h"
#include "xenia/gpu_host.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/ui/metal/metal_presenter.h"
#include "xenia/ui/presenter.h"
#include "xenia/ui/ui_drawer.h"

#include "imgui_overlay.h"
#if TARGET_OS_IPHONE
#include "xenia/ui/ios/game/surface_ios.h"
#else
#include "xenia/ui/surface_mac.h"
#endif
#include "xenia/ui/window.h"
#include "xenia/ui/windowed_app_context.h"

namespace rivals::metal {

namespace {

constexpr rex::u32 kPhysicalSize = 0x20000000;

// Whether the guest picture is stretched over the whole view instead of letterboxed inside it.
std::atomic<bool> g_fill_display{false};

#if TARGET_OS_IPHONE
constexpr double kGuestAspect = 16.0 / 9.0;

// The surface asks its view for the drawable's aspect ratio through this selector. A drawable of
// the guest's own shape has no bars, and the layer stretches it over the view. Zero leaves the
// drawable the shape of the view, with the guest picture letterboxed in it.
CGFloat DrawableAspectRatio(id, SEL) {
  return g_fill_display.load(std::memory_order_relaxed) ? CGFloat(kGuestAspect) : CGFloat(0);
}

void AnswerDrawableAspectRatio(UIView* view) {
  class_addMethod([view class], NSSelectorFromString(@"xeniaDrawableAspectRatio"),
                  reinterpret_cast<IMP>(&DrawableAspectRatio), "d@:");
}

using HostView = UIView;
using HostViewSurface = xe::ui::iOSUIViewSurface;
constexpr xe::ui::Surface::TypeFlags kHostSurfaceType = xe::ui::Surface::kTypeFlag_iOSUIView;
#else
using HostView = NSView;
using HostViewSurface = xe::ui::MacNSViewSurface;
constexpr xe::ui::Surface::TypeFlags kHostSurfaceType = xe::ui::Surface::kTypeFlag_MacNSView;
#endif

// The renderer's UI thread work, run when the host presents.
class HostedAppContext final : public xe::ui::WindowedAppContext {
 public:
  void NotifyUILoopOfPendingFunctions() override {
    pending_.store(true, std::memory_order_release);
  }
  void PlatformQuitFromUIThread() override {}

  void Pump() {
    if (pending_.exchange(false, std::memory_order_acq_rel)) {
      ExecutePendingFunctionsFromUIThread();
    }
  }

 private:
  std::atomic<bool> pending_{false};
};

// The host's window as the renderer's presenter sees it.
class HostedWindow final : public xe::ui::Window {
 public:
  HostedWindow(xe::ui::WindowedAppContext& app_context, HostView* view)
      : xe::ui::Window(app_context, "", 1280, 720), view_(view) {}
  ~HostedWindow() override { EnterDestructor(); }

  void Resize(uint32_t width, uint32_t height) {
    WindowDestructionReceiver destruction_receiver(this);
    OnActualSizeUpdate(width, height, destruction_receiver);
  }

  // Has the presenter read the surface's size again.
  void RefreshSurfaceSize() {
    if (xe::ui::Presenter* current = presenter()) {
      current->OnSurfaceResizeFromUIThread();
    }
  }

  void Paint(bool force) {
    if (paint_requested_.exchange(false, std::memory_order_acq_rel) || force) {
      OnPaint(force);
    }
  }

 protected:
  bool OpenImpl() override {
    CGRect bounds = [view_ bounds];
    WindowDestructionReceiver destruction_receiver(this);
    OnActualSizeUpdate(uint32_t(bounds.size.width), uint32_t(bounds.size.height),
                       destruction_receiver);
    return true;
  }
  void RequestCloseImpl() override {}
  std::unique_ptr<xe::ui::Surface> CreateSurfaceImpl(
      xe::ui::Surface::TypeFlags allowed_types) override {
    if (!(allowed_types & kHostSurfaceType)) {
      return nullptr;
    }
    return std::make_unique<HostViewSurface>(view_);
  }
  void RequestPaintImpl() override { paint_requested_.store(true, std::memory_order_release); }

 private:
  HostView* view_;
  std::atomic<bool> paint_requested_{false};
};

// Draws the host's overlays over the guest picture when the presenter paints.
class OverlayDrawer final : public xe::ui::UIDrawer {
 public:
  void SetDrawData(ImDrawData* draw_data) { draw_data_ = draw_data; }
  bool HasDrawData() const { return draw_data_ != nullptr; }

  void Draw(xe::ui::UIDrawContext& context) override {
    if (!draw_data_) {
      return;
    }
    auto& metal_context = static_cast<xe::ui::metal::MetalUIDrawContext&>(context);
    overlay_.Render(*draw_data_, (__bridge void*)metal_context.render_encoder(),
                    context.render_target_width(), context.render_target_height());
  }

 private:
  ImGuiOverlay overlay_;
  ImDrawData* draw_data_ = nullptr;
};

class HostedGraphicsSystem final : public xe::gpu::metal::MetalGraphicsSystem {
 public:
  uint32_t ReadRegisterIndex(uint32_t index) { return ReadRegister(index * 4); }
  void WriteRegisterIndex(uint32_t index, uint32_t value) { WriteRegister(index * 4, value); }
};

// Releases the renderer's global lock for the scope, if the calling thread holds it. The host
// takes its own watch lock inside calls made here, and it calls the renderer back under that same
// lock, where the renderer takes the global lock.
class GlobalLockRelease {
 public:
  GlobalLockRelease() {
    auto& mutex = xe::global_critical_region::mutex();
    while (mutex.is_held_by_current_thread()) {
      mutex.unlock();
      ++depth_;
    }
  }
  ~GlobalLockRelease() {
    auto& mutex = xe::global_critical_region::mutex();
    for (uint32_t i = 0; i < depth_; ++i) {
      mutex.lock();
    }
  }

 private:
  uint32_t depth_ = 0;
};

class Host final : public xe::GpuHost {
 public:
  Host(const rex::TitleInfo& info, rex::IPhysicalMemory& memory, rex::IPhysicalWriteWatch& watch,
       rex::IGuestInterrupts& interrupts)
      : title_id_(info.title_id), watch_(watch), interrupts_(interrupts) {
    if (auto span = memory.GetWritablePhysicalSpan({0, kPhysicalSize})) {
      membase_ = reinterpret_cast<uint8_t*>(span->data());
    }
  }

  bool IsValid() const { return membase_ != nullptr; }
  void Close() { open_.store(false, std::memory_order_release); }

  uint8_t* PhysicalMembase() override { return membase_; }
  uint8_t* TranslateVirtual(uint32_t guest_address) override {
    // Every guest view of physical memory, the 0x7F window included, maps it from byte zero.
    return membase_ + (guest_address & (kPhysicalSize - 1));
  }
  uint32_t TitleId() override { return title_id_; }
  bool IsTitleOpen() override { return open_.load(std::memory_order_acquire); }

  void RaiseGraphicsInterrupt(uint32_t source, uint32_t cpu) override {
    if (auto raised = interrupts_.RaiseGraphicsInterrupt(source, cpu); !raised) {
      XELOGE("Graphics interrupt refused: {}", raised.error().message);
    }
  }

  void* StartThread(const std::string& name, std::function<void()> fn) override {
    auto started = interrupts_.StartHostThread(
        name, [fn = std::move(fn)](std::stop_token) mutable { fn(); });
    if (!started) {
      XELOGE("Host thread {} did not start: {}", name, started.error().message);
      return nullptr;
    }
    return new rex::ScopeGuard(std::move(*started));
  }
  void JoinThread(void* thread) override { delete static_cast<rex::ScopeGuard*>(thread); }

  void* RegisterInvalidationCallback(InvalidationCallback callback, void* context) override {
    auto* listener = new Listener(callback, context);
    listener->registration = watch_.AddWriteListener(*listener);
    return listener;
  }
  void UnregisterInvalidationCallback(void* handle) override {
    GlobalLockRelease release;
    delete static_cast<Listener*>(handle);
  }
  void WatchPhysicalWrites(uint32_t physical_address, uint32_t length) override {
    GlobalLockRelease release;
    watch_.WatchPhysicalWrites({physical_address, length});
  }
  bool QueryPhysicalRegion(uint32_t physical_address, uint32_t* region_base,
                           uint32_t* region_size) override {
    if (physical_address >= kPhysicalSize) {
      return false;
    }
    *region_base = physical_address & ~uint32_t(0xFFF);
    *region_size = kPhysicalSize - *region_base;
    return true;
  }

 private:
  struct Listener final : rex::IPhysicalWriteListener {
    Listener(InvalidationCallback callback, void* context)
        : callback(callback), context(context) {}
    rex::PhysicalRange OnPhysicalWrite(rex::PhysicalRange range, bool exact) override {
      auto global_lock = xe::global_critical_region::AcquireDirect();
      auto invalidated = callback(context, range.address, range.length, exact);
      return {invalidated.first, invalidated.second};
    }
    InvalidationCallback callback;
    void* context;
    rex::ScopeGuard registration;
  };

  uint32_t title_id_;
  uint8_t* membase_ = nullptr;
  rex::IPhysicalWriteWatch& watch_;
  rex::IGuestInterrupts& interrupts_;
  std::atomic<bool> open_{true};
};

std::mutex g_frame_mutex;
std::condition_variable g_frame_signal;
uint64_t g_swap_count = 0;

void OnGuestOutputRefreshed() {
  // Only the renderer's command thread comes here.
  // Every report says where the period's time went, so that a drop can be told apart: a few long
  // frames (a hitch) from all frames slow (the GPU or the game not keeping up).
  static constexpr uint32_t kReportFrames = 300;
  static uint32_t frames = 0;
  static uint32_t late_frames = 0;
  static double longest_ms = 0.0;
  static auto period_start = std::chrono::steady_clock::now();
  static auto last_frame = period_start;
  static uint64_t last_busy_ns = 0;
  static uint64_t last_wait_ticks = 0;
  static uint64_t last_compiled = 0;
  const auto now = std::chrono::steady_clock::now();
  const double frame_ms = std::chrono::duration<double, std::milli>(now - last_frame).count();
  last_frame = now;
  longest_ms = std::max(longest_ms, frame_ms);
  if (frame_ms > 50.0) {
    ++late_frames;
  }
  if (++frames == kReportFrames) {
    const double seconds = std::chrono::duration<double>(now - period_start).count();
    const uint64_t busy_ns = xe::gpu::metal::gpu_timing.busy_ns.load(std::memory_order_relaxed);
    const uint64_t wait_ticks =
        xe::gpu::metal::gpu_timing.wait_ticks.load(std::memory_order_relaxed);
    const uint64_t compiled =
        xe::gpu::metal::compile_activity.finished.load(std::memory_order_relaxed);
    const double wait_seconds =
        double(wait_ticks - last_wait_ticks) / double(xe::Clock::QueryHostTickFrequency());
    const double scale = seconds > 0.0 ? 100.0 / seconds : 0.0;
    REXGPU_INFO("Metal: {:.1f} guest frames per second over the last {} frames; longest {:.0f} ms, "
                "{} over 50 ms; GPU busy {:.0f}%, waited on GPU {:.0f}%; {} compiles; heat {}",
                seconds > 0.0 ? frames / seconds : 0.0, frames, longest_ms, late_frames,
                double(busy_ns - last_busy_ns) * 1e-9 * scale, wait_seconds * scale,
                compiled - last_compiled, int(NSProcessInfo.processInfo.thermalState));
    frames = 0;
    late_frames = 0;
    longest_ms = 0.0;
    period_start = now;
    last_busy_ns = busy_ns;
    last_wait_ticks = wait_ticks;
    last_compiled = compiled;
  }
  {
    std::lock_guard lock(g_frame_mutex);
    ++g_swap_count;
  }
  g_frame_signal.notify_all();
}

std::filesystem::path ShaderStorageRoot() {
  NSArray<NSString*>* caches =
      NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
  if (caches.count == 0) {
    return {};
  }
  return std::filesystem::path([caches[0] fileSystemRepresentation]) / "rexgpu-xenos-metal";
}

class MetalDriver final : public rex::gpu::IXenosGraphicsDriver {
 public:
  std::string_view GetName() const override { return "metal"; }

  static MetalDriver* Current() { return current_; }

  // UI thread.
  void SetFillDisplay(bool fill) {
    g_fill_display.store(fill, std::memory_order_relaxed);
    if (window_) {
      window_->RefreshSurfaceSize();
    }
  }

  rex::Result<void> Initialize(rex::IDriverContext& context) override {
    context_ = &context;
    current_ = this;
    static std::once_flag logging_once;
    std::call_once(logging_once, [] { xe::InitializeLogging("rexgpu-xenos-metal"); });
    return {};
  }

  void Shutdown() override {
    DetachTitle();
    window_.reset();
    app_context_.reset();
    view_ = nil;
    context_ = nullptr;
    current_ = nullptr;
  }

  rex::Result<void> SetSurface(const rex::NativeWindow& window) override {
#if TARGET_OS_IPHONE
    // A view's backing layer names that view as its delegate.
    CAMetalLayer* layer = (__bridge CAMetalLayer*)window.layer;
    if (window.type != rex::NativeWindow::Type::kUIKit || !layer ||
        ![layer.delegate isKindOfClass:[UIView class]]) {
      return rex::Err(rex::ErrorCategory::kRuntime,
                      "The Metal driver needs a UIKit window with a Metal view");
    }
    view_ = (UIView*)layer.delegate;
    AnswerDrawableAspectRatio(view_);
#else
    if (window.type != rex::NativeWindow::Type::kCocoa || !window.window) {
      return rex::Err(rex::ErrorCategory::kRuntime, "The Metal driver needs a Cocoa window");
    }
    view_ = [(__bridge NSWindow*)window.window contentView];
#endif
    app_context_ = std::make_unique<HostedAppContext>();
    window_ = std::make_unique<HostedWindow>(*app_context_, view_);
    window_->Open();
    return {};
  }

  rex::Result<void> AttachTitle(const rex::TitleInfo& info, rex::IPhysicalMemory& memory,
                                rex::IPhysicalWriteWatch& watch,
                                rex::IGuestInterrupts& interrupts) override {
    host_ = std::make_unique<Host>(info, memory, watch, interrupts);
    if (!host_->IsValid()) {
      host_.reset();
      return rex::Err(rex::ErrorCategory::kRuntime, "Guest physical memory is not mapped whole");
    }
    xe::set_gpu_host(host_.get());
    memory_ = std::make_unique<xe::Memory>();
    processor_ = std::make_unique<xe::cpu::Processor>(memory_.get());
    kernel_state_ = std::make_unique<xe::kernel::KernelState>(memory_.get());

    graphics_system_ = std::make_unique<HostedGraphicsSystem>();
    // No app context: the presenter is made here, as nothing pumps the UI thread during attach.
    if (XFAILED(graphics_system_->Setup(processor_.get(), kernel_state_.get(), nullptr,
                                        window_ != nullptr))) {
      DetachTitle();
      return rex::Err(rex::ErrorCategory::kRuntime, "The Metal graphics system did not start");
    }
    // The host owns the guest callback. Any address makes the renderer deliver interrupts.
    graphics_system_->SetInterruptCallback(1, 0);
    xe::ui::Presenter::SetGuestOutputRefreshObserver(&OnGuestOutputRefreshed);

    if (const std::filesystem::path shader_root = ShaderStorageRoot(); !shader_root.empty()) {
      graphics_system_->InitializeShaderStorage(shader_root, info.title_id, false);
    }

    if (window_ && graphics_system_->presenter()) {
      xe::ui::Presenter* presenter = graphics_system_->presenter();
      RunOnUIThread([this, presenter] {
        window_->SetPresenter(presenter);
        presenter->AddUIDrawerFromUIThread(&overlay_drawer_, 0);
      });
    }
    return {};
  }

  void DetachTitle() override {
    if (!graphics_system_) {
      return;
    }
    host_->Close();
    xe::ui::Presenter::SetGuestOutputRefreshObserver(nullptr);
    if (window_) {
      RunOnUIThread([this] {
        if (xe::ui::Presenter* presenter = graphics_system_->presenter()) {
          presenter->RemoveUIDrawerFromUIThread(&overlay_drawer_);
        }
        window_->SetPresenter(nullptr);
      });
    }
    graphics_system_->Shutdown();
    graphics_system_.reset();
    kernel_state_.reset();
    processor_.reset();
    memory_.reset();
    xe::set_gpu_host(nullptr);
    host_.reset();
  }

  rex::gpu::FrameStatus WaitForFrame(rex::u32 timeout_ms) override {
    std::unique_lock lock(g_frame_mutex);
    g_frame_signal.wait_for(lock, std::chrono::milliseconds(timeout_ms),
                            [this] { return g_swap_count != swap_seen_; });
    rex::gpu::FrameStatus status;
    status.new_frame = g_swap_count != swap_seen_;
    swap_seen_ = g_swap_count;
    return status;
  }

  void ResizeSurface(rex::u32 width, rex::u32 height) override {
    if (window_) {
      window_->Resize(width, height);
    }
  }

  bool BeginPresent() override {
    if (!window_) {
      return false;
    }
    app_context_->Pump();
    return true;
  }
  void EndPresent() override {
    if (window_) {
      // The draw data lives only until the host's next overlay frame, so it is drawn now.
      window_->Paint(overlay_drawer_.HasDrawData());
    }
    overlay_drawer_.SetDrawData(nullptr);
  }
  void RenderOverlays(ImDrawData& draw_data) override { overlay_drawer_.SetDrawData(&draw_data); }

  void InitializeRingBuffer(rex::u32 address, rex::u32 size_log2) override {
    graphics_system_->InitializeRingBuffer(address, size_log2);
  }
  void EnableReadPointerWriteBack(rex::u32 address, rex::u32 block_size_log2) override {
    graphics_system_->EnableReadPointerWriteBack(address, block_size_log2);
  }
  rex::u32 ReadRegister(rex::u32 index) override {
    return graphics_system_->ReadRegisterIndex(index);
  }
  void WriteRegister(rex::u32 index, rex::u32 value) override {
    graphics_system_->WriteRegisterIndex(index, value);
  }

 private:
  void RunOnUIThread(rex::MoveOnlyFunction<void()> fn) {
    if (auto ran = context_->RunOnUIThread(std::move(fn)); !ran) {
      XELOGE("UI thread call failed: {}", ran.error().message);
    }
  }

  static inline MetalDriver* current_ = nullptr;
  rex::IDriverContext* context_ = nullptr;
  HostView* view_ = nil;
  std::unique_ptr<HostedAppContext> app_context_;
  std::unique_ptr<HostedWindow> window_;
  OverlayDrawer overlay_drawer_;
  std::unique_ptr<Host> host_;
  std::unique_ptr<xe::Memory> memory_;
  std::unique_ptr<xe::cpu::Processor> processor_;
  std::unique_ptr<xe::kernel::KernelState> kernel_state_;
  std::unique_ptr<HostedGraphicsSystem> graphics_system_;
  uint64_t swap_seen_ = 0;
};

std::unique_ptr<rex::IDriver> CreateDriver() {
  return std::make_unique<MetalDriver>();
}

constexpr std::array<rex::InterfaceType, 1> kRequired = {rex::gpu::IGraphicsSystem::kInterface};

constexpr std::array<rex::DriverRegistration, 1> kDrivers = {rex::DriverRegistration{
    rex::DriverType::kGraphics, "metal", rex::GraphicsFamily::kXenos, &CreateDriver}};

}  // namespace

class MetalXenosProvider final : public rex::IModule, public rex::IDriverModule {
 public:
  REX_MODULE_SERVES(::rex::IDriverModule)

  std::string_view GetName() const override { return "rexgpu-xenos-metal"; }
  std::span<const rex::InterfaceType> GetRequiredInterfaces() const override { return kRequired; }
  [[nodiscard]] rex::Result<void> Connect(rex::IInterfaceFactory& factory) override {
    (void)factory;
    return {};
  }
  void Disconnect() override {}
  [[nodiscard]] rex::Result<void> Init() override { return {}; }
  void Shutdown() override {}
  rex::IInterface* QueryInterface(std::string_view name, rex::u32 version) override {
    return rex::FindModuleInterface<rex::IDriverModule>(*this, name, version);
  }
  std::span<const rex::DriverRegistration> GetDrivers() const override { return kDrivers; }
};

}  // namespace rivals::metal

// For the app's own HUD and display controls, which find these by name.
extern "C" __attribute__((visibility("default"))) uint64_t RexMetalGpuBusyNanoseconds() {
  return xe::gpu::metal::gpu_timing.busy_ns.load(std::memory_order_relaxed);
}

// Shaders and pipelines waiting to compile, which is when the picture stutters.
extern "C" __attribute__((visibility("default"))) uint64_t RexMetalShaderBacklog() {
  const xe::gpu::metal::CompileActivitySample sample = xe::gpu::metal::SampleCompileActivity();
  return sample.queued > sample.finished ? sample.queued - sample.finished : 0;
}

extern "C" __attribute__((visibility("default"))) bool RexMetalGetFillDisplay() {
  return rivals::metal::g_fill_display.load(std::memory_order_relaxed);
}

// UI thread only. False when no Metal driver is running.
extern "C" __attribute__((visibility("default"))) bool RexMetalSetFillDisplay(bool fill) {
  rivals::metal::MetalDriver* driver = rivals::metal::MetalDriver::Current();
  if (!driver) {
    return false;
  }
  driver->SetFillDisplay(fill);
  return true;
}

REX_DECLARE_MODULE(rivals::metal::MetalXenosProvider)
