window.vestaCreateClient = function (url, key) {
  return window.supabase.createClient(url, key, {
    auth: {
      persistSession: true,
      autoRefreshToken: true,
      detectSessionInUrl: true,
      flowType: "implicit",
      storage: window.localStorage
    }
  });
};

window.vestaConfirm = function ({ title, body, confirmLabel }) {
  if (document.getElementById("vesta-signout-dialog")) return Promise.resolve(false);
  return new Promise((resolve) => {
    const backdrop = document.createElement("div");
    backdrop.id = "vesta-signout-dialog";
    backdrop.style.cssText = "position:fixed;inset:0;z-index:80;display:grid;place-items:center;background:rgba(0,0,0,.55);padding:16px;";
    const card = document.createElement("div");
    card.setAttribute("role", "dialog");
    card.setAttribute("aria-modal", "true");
    card.style.cssText = "width:min(420px,100%);padding:24px;border-radius:20px;background:#16181f;color:#fff;box-shadow:0 24px 80px rgba(0,0,0,.45);font-family:-apple-system,BlinkMacSystemFont,'PingFang SC',sans-serif;";
    const heading = document.createElement("h2");
    heading.textContent = title;
    heading.style.cssText = "margin:0 0 8px;font-size:20px;";
    const copy = document.createElement("p");
    copy.textContent = body;
    copy.style.cssText = "margin:0 0 18px;color:rgba(255,255,255,.75);line-height:1.5;";
    const row = document.createElement("div");
    row.style.cssText = "display:flex;justify-content:flex-end;gap:10px;";
    const cancel = document.createElement("button");
    cancel.type = "button";
    cancel.textContent = "取消";
    cancel.style.cssText = "border:0;border-radius:999px;padding:10px 16px;background:rgba(255,255,255,.12);color:#fff;cursor:pointer;";
    const confirm = document.createElement("button");
    confirm.type = "button";
    confirm.textContent = confirmLabel;
    confirm.style.cssText = "border:0;border-radius:999px;padding:10px 16px;background:#ff3b30;color:#fff;font-weight:650;cursor:pointer;";
    const close = (accepted) => {
      backdrop.remove();
      resolve(accepted);
    };
    cancel.addEventListener("click", () => close(false));
    confirm.addEventListener("click", () => close(true));
    backdrop.addEventListener("click", (event) => {
      if (event.target === backdrop) close(false);
    });
    row.append(cancel, confirm);
    card.append(heading, copy, row);
    backdrop.append(card);
    document.body.append(backdrop);
    cancel.focus();
  });
};

window.vestaConfirmSignOut = function () {
  return window.vestaConfirm({
    title: "确认退出登录？",
    body: "退出后将无法同步会员状态和站内消息",
    confirmLabel: "确定退出"
  });
};
