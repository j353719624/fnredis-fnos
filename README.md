# Redis 7 for fnOS（飞牛）

Redis 7.0.15 原生 fnOS 应用（FPK），自包含二进制与 liblzf 运行库，安装零联网下载。RDB 快照持久化、仅监听 127.0.0.1、密码认证，可作缓存与任务队列底座，也可独立使用。

## 特性

- Redis 7.0.15（Debian bookworm 构建，glibc 原生）
- 仅监听 127.0.0.1:16379，密码认证
- RDB 快照三档 save 规则，正常停止时先落盘再退出；淘汰策略 `noeviction`（写满报错，不静默删 key）
- 数据卷存储，卸载默认保留
- 应用设置页在线改端口、内存上限、密码（保存即重启生效，失败自动回滚原配置）
- 安装/升级前自动把数据目录快照到共享目录 `fnredis/backup`（btrfs reflink，秒级），安装失败被回滚后下次安装自动恢复
- 卸载向导：保留数据（默认）/ 删除所有数据；卸载前停止进程并确认退出，不误伤其他 redis 实例

## 客户端对接

```
REDIS_ADDR=127.0.0.1:16379
REDIS_PASSWORD=<向导密码>
```

## 构建

Debian bookworm 官方 redis-server/redis-tools/liblzf1 deb 提取二进制 + liblzf.so.1，放入 `app/redis/` 与 `app/lib/`，`fnpack build` 即得。

## 版本

- 7.0.15-2：修复停用后启用报端口占用、卸载后进程不停止、设置页保存不生效、删除数据开关无效；新增安装前数据快照
- 7.0.15-1：Redis 7.0.15 + liblzf1 3.6

上游：https://redis.io ，BSD 授权
