// Copyright (c) 2026, The CAMO Project. BSD-3-Clause, see LICENSE.
// See camo_wallet_ffi.h. Glue only: all wallet logic is CAMO's libwallet (wallet2_api.h).
#include "camo_wallet_ffi.h"
#include "wallet/api/wallet2_api.h"

#include <mutex>
#include <sstream>
#include <string>

using namespace Monero;

struct camo_wallet {
  Wallet *w = nullptr;
  PendingTransaction *pending = nullptr;
  bool brand_new = false; // created just now and not connected yet: no payment can exist
  std::mutex op; // held while a payment is built, broadcast or dropped, and while the wallet closes
};

// Backing store for returned strings, one per thread: a call on one thread never moves or frees a string that another
// thread is still copying (reported by DeletedLeo, Dec 2026). Wiped before reuse, since it may hold the seed words.
static thread_local std::string g_scratch;

static thread_local std::string g_last_error;

static WalletManager *mgr() { return WalletManagerFactory::getWalletManager(); }
static NetworkType net(int n) { return n == 1 ? TESTNET : n == 2 ? STAGENET : MAINNET; }

static camo_wallet *wrap(Wallet *w) {
  if (!w) {
    g_last_error = mgr()->errorString();
    return nullptr;
  }
  if (w->status() != Wallet::Status_Ok) {
    g_last_error = w->errorString();
    mgr()->closeWallet(w, false);
    return nullptr;
  }
  auto *cw = new camo_wallet();
  cw->w = w;
  return cw;
}

static void wipe(std::string &s) {
  volatile char *p = s.empty() ? nullptr : &s[0]; // volatile: the compiler must not drop these writes
  for (size_t i = 0; i < s.size(); ++i) p[i] = 0;
  s.clear();
}

static const char *ret(std::string s) {
  wipe(g_scratch);
  g_scratch.assign(s);
  wipe(s);
  return g_scratch.c_str();
}

static const char *str(const char *s) { return s ? s : ""; }

// needs cw->op
static void drop_pending(camo_wallet *cw) {
  if (cw->pending) cw->w->disposeTransaction(cw->pending);
  cw->pending = nullptr;
}

// The library's error for a call that got no answer from the node.
static bool no_answer(const std::string &error) { return error.find("no connection to daemon") != std::string::npos; }
static bool reconnected(camo_wallet *cw) { return cw->w->connected() == Wallet::ConnectionStatus_Connected; }

extern "C" {

const char *camo_version(void) { return "camo-wallet-ffi 1"; } // bridge version; the library version comes from the camo build

int camo_wallet_exists(const char *path) { return mgr()->walletExists(str(path)) ? 1 : 0; }
int camo_address_valid(const char *address, int network) { return Wallet::addressValid(str(address), net(network)) ? 1 : 0; }
const char *camo_last_error(void) { return g_last_error.c_str(); }

camo_wallet *camo_wallet_create(const char *path, const char *password, const char *language, int network) {
  camo_wallet *cw = wrap(mgr()->createWallet(str(path), str(password), language ? language : "English", net(network)));
  if (cw) cw->brand_new = true;
  return cw;
}

camo_wallet *camo_wallet_restore_seed(const char *path, const char *password, const char *seed25, int network,
                                      uint64_t restore_height) {
  return wrap(mgr()->recoveryWallet(str(path), str(password), str(seed25), net(network), restore_height));
}

camo_wallet *camo_wallet_open(const char *path, const char *password, int network) {
  return wrap(mgr()->openWallet(str(path), str(password), net(network)));
}

int camo_wallet_close(camo_wallet *cw, int store) {
  if (!cw) return 0;
  bool ok;
  {
    std::lock_guard<std::mutex> guard(cw->op); // wait for a payment in progress
    drop_pending(cw);
    ok = mgr()->closeWallet(cw->w, store != 0);
  }
  delete cw; // the app makes no call after this one (FfiWallet.dispose waits for its background calls first)
  wipe(g_scratch);
  return ok ? 1 : 0;
}

const char *camo_wallet_error(camo_wallet *cw) { return ret(cw->w->errorString()); }
const char *camo_wallet_seed(camo_wallet *cw) { return ret(cw->w->seed()); }
const char *camo_wallet_address(camo_wallet *cw, uint32_t i) { return ret(cw->w->address(0, i)); }
uint32_t camo_wallet_num_subaddresses(camo_wallet *cw) { return static_cast<uint32_t>(cw->w->numSubaddresses(0)); }
int camo_wallet_add_subaddress(camo_wallet *cw, const char *label) {
  cw->w->addSubaddress(0, label ? label : "");
  return 1;
}
const char *camo_wallet_subaddress_label(camo_wallet *cw, uint32_t i) { return ret(cw->w->getSubaddressLabel(0, i)); }
int camo_wallet_set_subaddress_label(camo_wallet *cw, uint32_t i, const char *label) {
  cw->w->setSubaddressLabel(0, i, label ? label : "");
  return 1;
}

// True only for a node on this device itself (127.0.0.1, localhost or [::1], with or without a port).
static bool is_loopback(const char *daemon) {
  std::string d = daemon ? daemon : "";
  const auto scheme = d.find("://");
  if (scheme != std::string::npos) d = d.substr(scheme + 3);
  std::string host = d.substr(0, d.find('/'));
  if (!host.empty() && host[0] == '[') {
    const auto close = host.find(']');
    if (close == std::string::npos || (close + 1 < host.size() && host[close + 1] != ':')) return false;
    host = host.substr(0, close + 1);
  } else {
    host = host.substr(0, host.find(':'));
  }
  return host == "127.0.0.1" || host == "localhost" || host == "[::1]";
}

int camo_wallet_connect(camo_wallet *cw, const char *daemon, int trusted) {
  // init() moves the start of the scan to the node's latest block for any wallet that has not saved a scan yet. That is
  // right only for a wallet made this moment. One that was opened again (the app was killed before its first save, or it
  // was restored from its words) may already have been paid, so it keeps the start stored in its keys file.
  const uint64_t from = cw->w->getRefreshFromBlockHeight();
  if (!cw->w->init(str(daemon))) return 0;
  if (!cw->brand_new) cw->w->setRefreshFromBlockHeight(from);
  cw->brand_new = false;
  // A remote node is never trusted, whatever the caller asks: the library then picks the decoys itself and checks
  // what the node sends, so the node can't learn or choose the real spend. Only a node on this device may be trusted.
  cw->w->setTrustedDaemon(trusted != 0 && is_loopback(daemon));
  return 1;
}
int camo_wallet_start_refresh(camo_wallet *cw) {
  cw->w->startRefresh();
  return 1;
}
int camo_wallet_refresh_now(camo_wallet *cw) {
  if (!cw->w->refresh()) return 0;
  cw->w->store(""); // keep sync progress even if the app is killed right after
  return 1;
}
uint64_t camo_wallet_height(camo_wallet *cw) { return cw->w->blockChainHeight(); }
uint64_t camo_wallet_daemon_height(camo_wallet *cw) { return cw->w->daemonBlockChainHeight(); }
uint64_t camo_wallet_restore_height(camo_wallet *cw) { return cw->w->getRefreshFromBlockHeight(); }
int camo_wallet_connected(camo_wallet *cw) { return cw->w->connected() == Wallet::ConnectionStatus_Connected ? 1 : 0; }
int camo_wallet_synchronized(camo_wallet *cw) { return cw->w->synchronized() ? 1 : 0; }
uint64_t camo_wallet_balance(camo_wallet *cw) { return cw->w->balance(0); }
uint64_t camo_wallet_unlocked_balance(camo_wallet *cw) { return cw->w->unlockedBalance(0); }
int camo_wallet_store(camo_wallet *cw) { return cw->w->store("") ? 1 : 0; }

int camo_wallet_history_refresh(camo_wallet *cw) {
  cw->w->history()->refresh();
  return 1;
}
int camo_wallet_history_count(camo_wallet *cw) { return cw->w->history()->count(); }
const char *camo_wallet_history_row(camo_wallet *cw, int i) {
  TransactionInfo *t = cw->w->history()->transaction(i);
  if (!t) return nullptr;
  std::ostringstream s;
  s << (t->direction() == TransactionInfo::Direction_In ? 0 : 1) << '|' << t->amount() << '|' << t->fee() << '|'
    << static_cast<int64_t>(t->timestamp()) << '|' << t->confirmations() << '|' << t->hash() << '|'
    << (t->isCoinbase() ? 1 : 0);
  return ret(s.str());
}

int camo_wallet_prepare(camo_wallet *cw, const char *address, uint64_t amount, int sweep_all, int priority) {
  if (!cw) return 0;
  std::lock_guard<std::mutex> guard(cw->op);
  drop_pending(cw);
  // normal = the library's automatic choice (lowest fee unless the network is busy), fast = medium (5x), low = 1x
  const auto prio = priority == 3 ? PendingTransaction::Priority_Medium
                  : priority == 1 ? PendingTransaction::Priority_Low
                                  : PendingTransaction::Priority_Default;
  // mixin 0 = the library's default ring size (16, enforced by consensus)
  const auto build = [&] {
    cw->pending = cw->w->createTransaction(str(address), "", sweep_all ? optional<uint64_t>() : optional<uint64_t>(amount), 0, prio);
  };
  build();
  // The connection had died: reconnect and try once more. Nothing is sent here, so this is always safe.
  if (cw->pending && cw->pending->status() != PendingTransaction::Status_Ok && no_answer(cw->pending->errorString()) && reconnected(cw)) {
    drop_pending(cw);
    build();
  }
  if (!cw->pending || cw->pending->status() != PendingTransaction::Status_Ok) {
    g_last_error = cw->pending ? cw->pending->errorString() : cw->w->errorString();
    drop_pending(cw);
    return 0;
  }
  return 1;
}
uint64_t camo_wallet_prepared_fee(camo_wallet *cw) { return cw->pending ? cw->pending->fee() : 0; }
uint64_t camo_wallet_prepared_amount(camo_wallet *cw) { return cw->pending ? cw->pending->amount() : 0; }
const char *camo_wallet_commit(camo_wallet *cw) {
  if (!cw) return nullptr;
  std::lock_guard<std::mutex> guard(cw->op);
  if (!cw->pending) {
    g_last_error = "There is no prepared payment.";
    return nullptr;
  }
  std::string ids; // read before commit: the library empties the pending list as it broadcasts
  for (const auto &id : cw->pending->txid()) ids += (ids.empty() ? "" : ",") + id;
  bool sent = cw->pending->commit();
  bool unsure = false; // the payment left this device, but no answer came back
  if (!sent && no_answer(cw->pending->errorString())) {
    unsure = true;
    // Offer the very same signed transaction again: a node that already has it says OK, and the network can never
    // accept it twice. The library keeps its old error status, so success = no transaction left to send.
    if (reconnected(cw)) {
      cw->pending->commit();
      sent = cw->pending->txCount() == 0;
    }
  }
  if (!sent) {
    g_last_error = unsure ? "No answer from the node, so this payment may have gone out or not. Wait until the wallet is "
                            "synced again and check your balance and activity before you send it again."
                          : cw->pending->errorString();
    return nullptr;
  }
  drop_pending(cw);
  cw->w->store("");
  return ret(ids);
}
void camo_wallet_discard(camo_wallet *cw) {
  if (!cw) return;
  std::lock_guard<std::mutex> guard(cw->op);
  drop_pending(cw);
}
void camo_wipe_strings(void) { wipe(g_scratch); }

} // extern "C"
