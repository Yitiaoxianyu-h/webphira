// Phira Web 渲染性能设置（普通 script，必须在 gl.js 之前加载）。
//
// 这里集中管理页面侧的渲染选项，并把它们暴露给：
//   1. gl.js  —— 创建 WebGL 上下文时决定 WebGL2 / 高性能 GPU / 抗锯齿等属性；
//   2. host.js —— 通过 host_render_* 传给 wasm 侧，让游戏逻辑同步关闭昂贵特效；
//   3. index.html 右下角的设置齿轮 —— 用户随时切换。
//
// 重要说明：浏览器不会把 Vulkan 直接暴露给 WebAssembly。此处的「Vulkan / 高性能」
// 模式实际做的是：优先请求 WebGL2 + high-performance GPU（Windows/Linux 上
// ANGLE 通常以 Vulkan/D3D12 为后端，macOS 以 Metal 为后端），关闭抗锯齿和
// 高性能 GPU 以外的多余缓冲，并降低渲染分辨率与特效负载。这是浏览器里能稳定
// 做到的、最接近原生 Vulkan 的路线。WebGPU 能力也会被探测并显示在面板里。
(function () {
    "use strict";

    var KEY = "phira:render:v1";
    var DEFAULTS = {
        backend: "auto", // auto | vulkan | webgl
        scale: 1, // 渲染分辨率倍率（相对设备像素）
        fps: 0, // 0 = 跟随屏幕, 60 / 30 / 24 = 上限
        dprCap: 2, // 最高设备像素比，防止 3x 屏把 fill rate 打爆
        lowend: false, // 低配模式：关粒子 / FXAA / 后期特效 / MSAA
    };

    var settings = (function () {
        var out = {};
        Object.keys(DEFAULTS).forEach(function (k) { out[k] = DEFAULTS[k]; });
        try {
            var raw = window.localStorage.getItem(KEY);
            if (!raw) return out;
            var saved = JSON.parse(raw);
            if (saved && typeof saved === "object") {
                Object.keys(DEFAULTS).forEach(function (k) {
                    if (saved[k] !== undefined && saved[k] !== null) out[k] = saved[k];
                });
            }
        } catch (e) {}
        // 校验，避免损坏的存档把游戏弄崩。
        if (["auto", "vulkan", "webgl"].indexOf(out.backend) < 0) out.backend = "auto";
        if (!isFinite(out.scale) || out.scale < 0.4 || out.scale > 1) out.scale = 1;
        if ([0, 60, 30, 24].indexOf(out.fps) < 0) out.fps = 0;
        if (!isFinite(out.dprCap) || out.dprCap < 1 || out.dprCap > 4) out.dprCap = 2;
        out.lowend = !!out.lowend;
        return out;
    })();

    function save() {
        try { window.localStorage.setItem(KEY, JSON.stringify(settings)); } catch (e) {}
    }

    // ---- 帧率上限：gl.js 的动画循环用的是 window.requestAnimationFrame，
    //      这里在 gl.js 加载之前包一层，跳过多余的帧回调即可真正省电/降负载。
    var nativeRaf = window.requestAnimationFrame.bind(window);
    var capEnabled = false;
    var minInterval = 0;
    var lastTs = -Infinity;

    window.requestAnimationFrame = function (cb) {
        if (!capEnabled) return nativeRaf(cb);
        return nativeRaf(function (ts) {
            if (lastTs !== -Infinity && ts - lastTs < minInterval - 1.5) {
                // 本帧跳过：把同一个回调挂到下一帧（仍走本包装器）。
                window.requestAnimationFrame(cb);
                return;
            }
            lastTs = ts;
            cb(ts);
        });
    };

    function applyFpsCap() {
        capEnabled = settings.fps > 0;
        minInterval = capEnabled ? 1000 / settings.fps : 0;
        lastTs = -Infinity;
    }
    applyFpsCap();

    // ---- 能力探测（异步，只做一次）
    var caps = null;
    function detect() {
        if (caps) return caps;
        caps = { webgl: "", vulkanByGL: false, webgpu: false, gpuName: "", vulkan: false };
        try {
            var probe = document.createElement("canvas");
            var g = probe.getContext("webgl2") || probe.getContext("webgl");
            if (g) {
                var ext = g.getExtension("WEBGL_debug_renderer_info");
                var name = ext ? String(g.getParameter(ext.UNMASKED_RENDERER_WEBGL) || "") : "";
                caps.webgl = name;
                caps.vulkanByGL = /vulkan/i.test(name);
                // 立刻释放探测用的上下文，避免占用低配设备宝贵的 WebGL context 名额。
                var lose = g.getExtension("WEBGL_lose_context");
                if (lose) lose.loseContext();
            }
        } catch (e) {}

        try {
            if (navigator.gpu && navigator.gpu.requestAdapter) {
                navigator.gpu.requestAdapter({ powerPreference: "high-performance" }).then(function (adapter) {
                    if (!adapter) return;
                    caps.webgpu = true;
                    try {
                        var info = adapter.info || (adapter.requestAdapterInfo ? adapter.requestAdapterInfo() : null);
                        if (info) {
                            var parts = [info.vendor, info.architecture, info.device, info.description]
                                .filter(Boolean);
                            caps.gpuName = parts.join(" ");
                            if (/vulkan/i.test(caps.gpuName)) caps.vulkan = true;
                        }
                    } catch (e) {}
                    if (typeof window.__phiraRenderChanged === "function") window.__phiraRenderChanged();
                }).catch(function () {});
            }
        } catch (e) {}
        return caps;
    }

    var api = {
        get: function () {
            var out = {};
            Object.keys(settings).forEach(function (k) { out[k] = settings[k]; });
            return out;
        },
        set: function (key, value) {
            if (!(key in DEFAULTS)) return false;
            if (key === "scale") value = Math.max(0.4, Math.min(1, Number(value) || 1));
            if (key === "fps") value = [0, 60, 30, 24].indexOf(Number(value)) < 0 ? 0 : Number(value);
            if (key === "dprCap") value = Math.max(1, Math.min(4, Number(value) || 2));
            if (key === "backend" && ["auto", "vulkan", "webgl"].indexOf(value) < 0) return false;
            if (key === "lowend") value = !!value;
            if (settings[key] === value) return false;
            settings[key] = value;
            save();
            if (key === "fps") applyFpsCap();
            if (typeof window.__phiraRenderChanged === "function") window.__phiraRenderChanged();
            return true;
        },
        reset: function () {
            Object.keys(DEFAULTS).forEach(function (k) { settings[k] = DEFAULTS[k]; });
            save();
            applyFpsCap();
            if (typeof window.__phiraRenderChanged === "function") window.__phiraRenderChanged();
        },
        backend: function () { return settings.backend; },
        scale: function () { return settings.scale; },
        dprCap: function () { return settings.dprCap; },
        fps: function () { return settings.fps; },
        lowend: function () { return settings.lowend; },
        caps: detect,

        // 传给 gl.js：高性能模式用 WebGL2 + 高性能 GPU + 关闭抗锯齿。
        // preserveDrawingBuffer=false / desynchronized=true 可免掉每帧一次拷贝与合成等待。
        useWebGL2: function () { return settings.backend === "vulkan"; },
        glAttrs: function () {
            var perf = settings.backend === "vulkan";
            return {
                alpha: false,
                antialias: false, // Phira 自己有 FXAA/后期，浏览器 MSAA 纯属浪费
                depth: true,
                // Phira 的圆角/遮罩走的是 stencil 管线（prpr/src/ext.rs make_pipeline），
                // 关掉会让这些效果直接失效，所以这里必须保留。
                stencil: true,
                premultipliedAlpha: false,
                preserveDrawingBuffer: false,
                powerPreference: perf ? "high-performance" : "default",
                desynchronized: perf,
                failIfMajorPerformanceCaveat: false,
            };
        },
    };

    window.__phiraRender = api;
    // 尽早开始探测，用户打开面板时通常已经拿到结果。
    detect();
})();
