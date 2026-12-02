# 本地跑通会员闭环

不需要真实付款。默认使用内存存储。

```bash
cd "/Users/guanxiaoqi/Desktop/nothing/Xcode/website"
npm install
npm run start:memory
```

另开一个终端：

```bash
cd "/Users/guanxiaoqi/Desktop/nothing/Xcode/website"
npm run simulate
```

脚本会签名并发送 `checkout.session.completed`，检查永久会员、站内消息、重复通知被拦住、邮箱兜底、未匹配订单进入待认领、退款撤销，以及伪造签名返回 400。

正式库：

1. 在 Supabase SQL Editor 执行 `membership/supabase/membership.sql`。
2. 复制 `membership/.env.example` 为 `membership/.env`，填入 Stripe 测试密钥、Webhook 密钥和 Supabase service role。
3. `npm start`。
4. Stripe CLI：`stripe listen --forward-to localhost:8787/api/stripe/webhook`，把 CLI 打印的 `whsec_` 写入 `STRIPE_WEBHOOK_SECRET`。
5. 用已登录账号打开 `http://127.0.0.1:8787/checkout`。

Stripe 后台还要手动设置：Payment Link 的 After payment 跳转到 `https://你的域名/payment/success?session_id={CHECKOUT_SESSION_ID}`，并在 Webhook 里订阅 `checkout.session.completed` 和 `charge.refunded`。
