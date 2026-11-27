# s2s

Signal-to-Service 映射引擎：配置驱动的 CAN ↔ DDS ↔ SOME/IP 桥接，
纯 Racket，构建在家族协议包之上——[`dbc`](https://github.com/turlamai/dbc)
（CAN 数据库）、[`dds`](https://github.com/turlamai/dds)（RTPS/DDS）、
[`someip`](https://github.com/turlamai/someip)（SOME/IP）。Adaptive
AUTOSAR 信号转服务（S2S）的用户态实现。

## 示例

```racket
(require s2s)

(define router
  (make-router
   (list
    ;; CAN 遥测上行 -> DDS topic
    '((name . "telemetry-up")
      (from . (can (message 100) (signal EngineSpeed)))
      (to . (dds (topic Speed) (member kph)))
      (template . ((kph . 0) (gear . 0))))
    ;; SOME/IP 指令下行 -> 独立 CAN 报文（避免回环自激）
    '((name . "command-down")
      (from . (someip (event 0x8010) (field rpm)))
      (to . (can (message 200) (signal CmdSpeed)))))))

;; CAN 入站：解码后的帧喂给引擎
(define handle-frame
  (wire-can-source! router
                    (list '(can (message 100) (signal EngineSpeed)))
                    can-bridge))

;; DDS 出站：合并后的状态经 topic writer 发布
(wire-dds-sink! router '(dds (topic Speed) (member kph)) speed-topic)

;; SOME/IP 出站：合并后的状态通知订阅者
(wire-someip-sink! router '(someip (event 0x8010) (field rpm))
                   provider #x8010 event-codec)
```

引擎把路由值合并进每目标状态（来自路由的 `template`）并发布完整
样本——DDS writer 永远发完整 topic；发布成功后级联进同一引擎
（一个桥跑通 CAN→DDS→SOME/IP 链），链内带回环防护。

## 设计要点

- **样本统一**：CAN 物理值、DDS topic 成员、event 字段都是
  symbol → value 的 hash；路由用带标签路径寻址
  `(can (message 100) (signal EngineSpeed))`。
- **Transform** 在路由层做单位/类型适配——CAN 物理值带不精确的
  scale，服务成员常是精确整数；E2E 测试在路由处取整。
- **错误隔离**：单条路由失败记 warning，兄弟路由不受影响。
- **路由环**：引擎在单次 ingest 链内断环；跨传输回环需要配置纪律
  （下行走独立报文）——E2E 测试演示了上行/下行分离。

## 路线图

SocketCAN 传输、ARXML 映射导入、路由级 QoS（防抖、死区）、配置文件
加载。

## 开发

```sh
raco pkg install --auto --link ~/Codes/dbc ~/Codes/dds ~/Codes/someip
raco test .
raco setup s2s     # 构建 scribble 文档
```

E2E 测试（`test/s2s-e2e.rkt`）在 127.0.0.1 上走真实 UDP：dbc 伪造
CAN 帧、真实 DDS 参与者、静态 SOME/IP provider/consumer。

## 许可

Apache-2.0
