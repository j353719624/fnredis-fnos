# Redis 7 (WeKnora 缓存) for fnOS（飞牛）

Redis 7.0.15 原生 fnOS 应用（FPK），自包含二进制与 liblzf 运行库，安装零联网下载。AOF/RDB 持久化、仅监听 127.0.0.1、密码认证。为 WeKnora 提供缓存与任务队列底座。

## 特性
- Redis 7.0.15（Debian bookworm 构建，glibc 原生）
- 仅监听 127.0.0.1:16379，密码认证（SCRAM 不适用，redis 自带 ACL）
- AOF 每秒持久化 + RDB 快照三档 save 规则
- 数据卷存储，卸载默认保留
- 应用设置页在线改端口、内存上限、密码

## WeKnora 对接
.env 中 REDIS_ADDR=127.0.0.1:16379、REDIS_PASSWORD=向导密码，重启 WeKnora 即可。

## 构建
Debian bookworm 官方 redis-server/redis-tools/liblzf1 deb 提取二进制 + liblzf.so.1，放入 app/redis/ 与 app/lib/，fnpack build 即得。

## 版本
7.0.15-1：Redis 7.0.15 + liblzf1 3.6
上游：https://redis.io ，BSD 授权
