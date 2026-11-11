# Dopamine-roothide — 内核文件下载修复版

基于 `https://github.com/roothide/Dopamine-roothide` 分支 `3.x`
上游提交：`9617d75`（2026-11-06，版本 3.0.13-30）

---

## 这个版本改了什么

**只改内核文件获取（kernelcache acquisition）。所有漏洞利用代码原样未动。**

原始版本的 `libgrabkernel2` 在国内网络下经常下载内核文件失败，原因和修复如下。

### 1. 请求层（`libpartial.a`，源码在 `BaseBin/_external/partial/`）

| 问题 | 修复 |
| --- | --- |
| 默认 `NSURLSession` 会协商 `Accept-Encoding: gzip`，gzip 下字节偏移与 Range 不对应，部分 CDN 直接回退全量或超时 | 显式发送 `Accept-Encoding: identity` |
| 无 UA，国内 CDN 边缘对非浏览器请求行为不一致 | 加 Safari 风格 UA、`Accept`、`Accept-Language`、`Connection` |
| `HEAD` 请求拿不到 `content-length` 就整体失败 | HEAD 失败时改用 `GET bytes=0-0`，从 `Content-Range` 读总长度 |
| 没有 `If-Range`，CDN 可能回源并超时 | 记录首次响应的 `ETag`，后续所有 Range 请求带 `If-Range` |
| 超时 60 秒，弱网下不够 | 请求 120 秒 / 资源 900 秒 |
| 服务器忽略 Range 返回 200 时直接报错 | 把 200 响应裁剪回请求区间继续 |
| 短读（数据不完整）也被当作成功 | 显式报错，避免写入损坏归档 |

### 2. 下载调度层（`libgrabkernel2.a`，源码在 `BaseBin/_external/libgrabkernel2/`）

| 原行为 | 现行为 |
| --- | --- |
| `bestLinkFromSources` 只取第一个可用链接 | 收集全部候选（https + http、ipsw + ota）逐个尝试 |
| 失败即失败，无重试 | 每个候选重试 3 次，间隔 1 秒 |
| 无摘要校验 | 用 `BuildManifest.plist` 里的 digest 校验下载结果，不匹配不写盘 |
| 失败后降级下载整个 IPSW（数 GB，必然超时） | 移除整包兜底，只做 Range 切片 |
| 只下载 kernelcache | 补上 Dopamine 需要的 `grab_images()` / `grab_images_for()`，同时尝试 `sptm.im4p` / `txm.im4p`（可选，A11 及更早没有这两个，缺失不算失败） |

### 3. 空指针防护（2 处，不改变功能路径）

`BaseBin/libjailbreak/src/util.c` — `boot_manifest_hash()`：

```c
// 原来：取不到 boot-manifest-hash 时返回 NULL
// 现在：返回空字符串
return gBuf ? gBuf : gEmpty;
```

顺手补了 `IOObjectRelease(registryEntry)`（原代码泄漏了这个对象）。

`Application/Dopamine/Jailbreak/DOEnvironmentManager.m`：

- `activePrebootPath` — 哈希为空时返回 `nil`，不再把 NULL 传给 `stringWithUTF8String:`
- `ensureJailbreakRootExists` — 拿不到 preboot 路径时返回明确错误
- `accessibleSPTMPath` / `accessibleTXMPath` — preboot 路径为 `nil` 时跳过

为什么需要：原版只在 `getuid() == 0` 或 TrollStore 安装时才调用 `activePrebootPath`，普通 IPA 安装不会触发。但只要满足那两个条件，原版同样会崩。

**`accessibleKernelPath` 的逻辑保持作者原样**，只是它调用的 `grab_images()` 换成了新实现。

---

## 未改动的部分

```
Application/Dopamine/Exploits/          11 个漏洞利用组件，零改动
DOExploit.m                             漏洞选择逻辑，零改动
DOExploitManager.m                      零改动
DOJailbreaker.m                         越狱主流程，零改动
BaseBin/ 除 util.c 外的全部文件          零改动
Packages/                               零改动
所有 Info.plist                         零改动
```

---

## 完整改动清单

```
M  Application/Dopamine/Dependencies/libgrabkernel2.a      预编译库（arm64 + arm64e）
M  Application/Dopamine/Dependencies/libpartial.a          预编译库（arm64 + arm64e）
M  Application/Dopamine/Jailbreak/DOEnvironmentManager.m   +33 行
M  BaseBin/libjailbreak/src/util.c                         +25 行
A  BaseBin/_external/libgrabkernel2/                       新源码
A  BaseBin/_external/partial/                              新源码
A  BaseBin/_external/build/                                构建产物（fat .a）
```

详细补丁见同目录 `CHANGES.patch`。

---

## 编译

需要 macOS + Xcode，另外两个依赖：

```bash
# 1. Theos（rootlesshooks / roothidehooks 需要）
export THEOS=$HOME/theos

# 2. trustcache 工具（BaseBin/Makefile 会调用）
git clone https://github.com/CRKatri/trustcache /tmp/trustcache
cd /tmp/trustcache
make OPENSSL=1 CPPFLAGS="-DVERSION=2.0 $(brew --prefix openssl)/include" \
               LDFLAGS="-L$(brew --prefix openssl)/lib"
mkdir -p ~/.local/bin && cp trustcache ~/.local/bin/
export PATH="$HOME/.local/bin:$PATH"
```

然后：

```bash
cd Dopamine-roothide
make -C BaseBin        # 约 10 分钟
make -C Packages       # 生成 deb 资源，必须先于 Application
make -C Application    # 产出 Application/Dopamine-roothide-3.0.13-30.ipa
```

> `make -C Packages` 必须在 `make -C Application` 之前跑，否则 Xcode 会因为找不到
> `Packages/libroot/libroot.deb` 和 `Packages/libkrw-provider/libkrw-dopamine.deb` 失败。

如果 Theos 的子项目编译报 module cache 过期：

```bash
rm -rf ~/Library/Caches/clang/ModuleCache
find BaseBin -maxdepth 3 -name ".theos" -type d -exec rm -rf {} +
```

---

## 重新生成两个静态库

源码改过之后：

```bash
cd BaseBin/_external
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
for arch in arm64 arm64e; do
  mkdir -p build/$arch
  for f in partial/src/partial.m \
           libgrabkernel2/src/utils.m \
           libgrabkernel2/src/appledb.m \
           libgrabkernel2/src/grabkernel.m; do
    xcrun --sdk iphoneos clang -fobjc-arc -O2 -fembed-bitcode-marker \
      -target "$arch-apple-ios15.0" -isysroot "$SDK" \
      -I libgrabkernel2/include -I libgrabkernel2/include/libgrabkernel2 \
      -I partial/include \
      -c "$f" -o "build/$arch/$(basename $f .m).o"
  done
  xcrun -sdk iphoneos ar rcs build/libpartial-$arch.a     build/$arch/partial.o
  xcrun -sdk iphoneos ar rcs build/libgrabkernel2-$arch.a build/$arch/{utils,appledb,grabkernel}.o
done
xcrun lipo -create build/libpartial-arm64.a     build/libpartial-arm64e.a     -output build/libpartial.a
xcrun lipo -create build/libgrabkernel2-arm64.a build/libgrabkernel2-arm64e.a -output build/libgrabkernel2.a
cp build/libpartial.a     ../../Application/Dopamine/Dependencies/
cp build/libgrabkernel2.a ../../Application/Dopamine/Dependencies/
```

---

## 运行时日志

修复生效后，越狱时的日志会从这样：

```
Downloading Kernel
Failed to find kernelcache. Ensure your device is properly connected to the internet.
```

变成这样：

```
Downloading Kernel
Trying firmware URL: https://updates.cdn-apple.com/.../iPhoneXX_16.x_20XXX_Restore.ipsw (OTA: no)
libgrabkernel2: Downloading BuildManifest.plist...
libgrabkernel2: Downloading kernelcache.release.xxxxxxxx to .../Documents/kernelcache...
libgrabkernel2: Downloaded kernelcache!
Kernel at .../Documents/kernelcache
Patchfinding
```

抓日志：

```bash
idevicesyslog -u <UDID> | grep -E "libgrabkernel2|Kernelcache|Trying firmware|Retrying|Downloaded|Patchfinding"
```

`Retrying range download (attempt 2/3)` 出现是正常的，说明重试机制在起作用。

---

## 已知边界

- 只验证过 A11 / iOS 16.7.16 (20H392) 的 kernelcache 下载，命中 `kernelcache.release.iphone10b`，SHA384 与 `BuildManifest.plist` 匹配。
- PPL / SPTM 绕过、bootstrap 安装、launchd 注入等全部沿用上游代码，未做任何验证或修改。
- `grab_images` 会尝试下载 `sptm.im4p` / `txm.im4p`，下载不到只记日志不算失败——A11 及更早机型本来就没有这两个文件。

---

## 许可

上游 Dopamine-roothide 为 MIT 许可，见 `LICENSE.md`。
引入的 `libgrabkernel2` 与 `partial` 分别遵循其原始许可，见 `BaseBin/_external/` 下各自目录。
