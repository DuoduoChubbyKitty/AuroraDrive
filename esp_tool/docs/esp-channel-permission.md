# ESP 通道权限约束（2026-11-27 实测）

## 结论：共享内存必须由普通用户创建，不能由 sudo 创建

## 症状

```
[writer] shm_open 失败 errno=13 (Permission denied)
读端: ✗ R1 能映射外部 ESP 通道 — 未连接
```

## 根因

用 `sudo ./esp_read` 运行时，`shm_open("/aurora_esp_v1", O_CREAT, 0600)`
创建的对象 **owner = root，mode = 0600**。
AuroraDrive 以普通用户 `dupi` 运行，读端 `shm_open(O_RDONLY)` 被拒绝。

## 验证

```bash
# 清理 root 拥有的残留对象
sudo python3 -c "import ctypes,ctypes.util; \
  ctypes.CDLL(ctypes.util.find_library('c')).shm_unlink(b'/aurora_esp_v1')"

# 以普通用户身份写 → 读端正常
./esp_test_writer --static --seconds 60 &
AURORA_ESP_READ_EXISTING=1 swift run AuroraDrive --esp-selftest
# → 6 通过 / 0 失败
```

## 架构含义

内存读取需要 sudo（`task_for_pid` 特权），
但通道发布必须以普通用户身份。

两种解法：
1. **两进程**：sudo 进程读内存 → 通过管道/文件传给普通用户进程 → 后者写 shm
2. **降权**：sudo 进程 `setuid` 到目标用户后再创建 shm（更复杂，需谨慎）

方案 1 更简单可靠，且不涉及降权操作。
