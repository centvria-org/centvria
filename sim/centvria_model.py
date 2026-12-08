"""Port 1:1 en Python de src/Centvria.sol, para verificar la lógica económica.

Usa enteros como la EVM (división entera con truncamiento). No reemplaza
las pruebas en Solidity: sirve para revisar la matemática y los casos raros.
"""

DAY = 86_400
EXPIRY_DAYS = 36_500
REMINT_DAYS = 1_825
REMINT_SECONDS = REMINT_DAYS * DAY
ERA_MINUTES = 2_102_400
ERA_SECONDS = ERA_MINUTES * 60
INITIAL_REWARD_PER_MINUTE = 23_782_343_980_000_000_000
ETHER = 10**18
MAX_SUPPLY = 100_000_000 * ETHER
PREMINE = 1 * ETHER
MAX_BASE_EMISSION = MAX_SUPPLY - PREMINE
RATE_PRECISION = 10**27
RPT_PRECISION = 10**18
MAX_AUTO_SYNC_DAYS = 400


class Revert(Exception):
    pass


class Centvria:
    def __init__(self, genesis_wallet, now):
        self.now = now
        self.genesis_time = now
        self.genesis_day = now // DAY
        self.last_synced_day = self.genesis_day
        self.last_accrual_time = now
        self.reward_per_token = 0
        self.pending_rewards = 0
        self.total_staked = 0
        self.remint_rate = 0
        self.total_supply = 0
        self.raw = {}
        self.lots = {}  # account -> list of [day, amount] (FIFO)
        self.wallet_day_total = {}
        self.stake_day_total = {}
        self.stake_day_weight = {}
        self.claimed_total = 0
        self.forfeited_total = 0
        self.rate_end = {}
        self.stakes = {}  # user -> dict
        self.allowances = {}
        self.burned_total = 0
        self.remint_scheduled_total = 0
        self.total_supply = PREMINE
        self._credit(genesis_wallet, PREMINE, self.genesis_day)

    # --- helpers -----------------------------------------------------------
    def today(self):
        return self.now // DAY

    def warp(self, t):
        assert t >= self.now
        self.now = t

    def balance_of(self, a):
        today = self.today()
        expired = 0
        for day, amt in self.lots.get(a, []):
            if day + EXPIRY_DAYS > today:
                break
            expired += amt
        return self.raw.get(a, 0) - expired

    # --- ERC-20 ------------------------------------------------------------
    def transfer(self, frm, to, amount):
        self._auto_sync()
        today = self.today()
        if amount > 0:
            self._debit(frm, amount, today)
            self._credit(to, amount, today)

    def _debit(self, a, amount, today):
        self._prune(a, today)
        if self.raw.get(a, 0) < amount:
            raise Revert("InsufficientBalance")
        self.raw[a] -= amount
        remaining = amount
        lots = self.lots.setdefault(a, [])
        while remaining > 0:
            lot = lots[0]
            take = min(lot[1], remaining)
            lot[1] -= take
            self.wallet_day_total[lot[0]] -= take
            remaining -= take
            if lot[1] == 0:
                lots.pop(0)

    def _credit(self, a, amount, today):
        lots = self.lots.setdefault(a, [])
        if lots and lots[-1][0] == today:
            lots[-1][1] += amount
        else:
            lots.append([today, amount])
        self.raw[a] = self.raw.get(a, 0) + amount
        self.wallet_day_total[today] = self.wallet_day_total.get(today, 0) + amount

    def _prune(self, a, today):
        lots = self.lots.get(a, [])
        expired = 0
        while lots and lots[0][0] + EXPIRY_DAYS <= today:
            expired += lots.pop(0)[1]
        self.raw[a] = self.raw.get(a, 0) - expired

    # --- staking -----------------------------------------------------------
    def _s(self, u):
        return self.stakes.setdefault(u, dict(amount=0, touch=0, urpt=0))

    def stake(self, u, amount):
        self._auto_sync()
        today = self.today()
        cur = self._settle_and_remove(u, today)
        self._debit(u, amount, today)
        self.total_staked += amount
        self._add_to_bucket(u, cur + amount, today)
        if self.pending_rewards > 0 and self.total_staked > 0:
            p = self.pending_rewards
            self.pending_rewards = 0
            self._distribute(p)

    def unstake(self, u, amount):
        self._auto_sync()
        today = self.today()
        cur = self._settle_and_remove(u, today)
        if amount > cur:
            raise Revert("InsufficientStake")
        self.total_staked -= amount
        self._add_to_bucket(u, cur - amount, today)
        if amount > 0:
            self._credit(u, amount, today)

    def claim(self, u):
        self._auto_sync()
        today = self.today()
        cur = self._settle_and_remove(u, today)
        self._add_to_bucket(u, cur, today)

    def _settle_and_remove(self, u, today):
        s = self._s(u)
        cur = s["amount"]
        if cur == 0:
            return 0
        if today >= s["touch"] + EXPIRY_DAYS:
            s["amount"] = 0
            return 0
        owed = cur * (self.reward_per_token - s["urpt"]) // RPT_PRECISION
        self.stake_day_total[s["touch"]] -= cur
        self.stake_day_weight[s["touch"]] -= cur * s["urpt"]
        s["amount"] = 0
        if owed > 0:
            self.total_supply += owed
            self.claimed_total += owed
            self._credit(u, owed, today)
        return cur

    def _add_to_bucket(self, u, amount, today):
        s = self._s(u)
        s["amount"] = amount
        s["touch"] = today
        s["urpt"] = self.reward_per_token
        if amount > 0:
            self.stake_day_total[today] = self.stake_day_total.get(today, 0) + amount
            self.stake_day_weight[today] = self.stake_day_weight.get(today, 0) + amount * self.reward_per_token

    def _distribute(self, amount):
        if amount == 0:
            return
        if self.total_staked == 0:
            self.pending_rewards += amount
        else:
            self.reward_per_token += amount * RPT_PRECISION // self.total_staked

    # --- sync --------------------------------------------------------------
    def _auto_sync(self):
        pending = self.today() - self.last_synced_day
        if pending > MAX_AUTO_SYNC_DAYS:
            raise Revert("SyncRequired")
        self._sync_to(self.today())

    def sync(self, max_days):
        target = min(self.last_synced_day + max_days, self.today())
        self._sync_to(target)

    def _sync_to(self, target):
        day = self.last_synced_day
        while day < target:
            day += 1
            self._accrue(day * DAY)
            self.remint_rate -= self.rate_end.get(day, 0)
            if day >= self.genesis_day + EXPIRY_DAYS:
                dd = day - EXPIRY_DAYS
                w = self.wallet_day_total.get(dd, 0)
                st = self.stake_day_total.get(dd, 0)
                forfeited = 0
                if st > 0:
                    forfeited = (self.reward_per_token * st - self.stake_day_weight.get(dd, 0)) // RPT_PRECISION
                    self.total_staked -= st
                    self.stake_day_total[dd] = 0
                    self.stake_day_weight[dd] = 0
                if w > 0:
                    self.wallet_day_total[dd] = 0
                burned = w + st
                if burned > 0:
                    self.total_supply -= burned
                    self.burned_total += burned
                self.forfeited_total += forfeited
                if burned + forfeited > 0:
                    self._schedule_remint(burned + forfeited, day)
        self.last_synced_day = day
        if day == self.today():
            self._accrue(self.now)

    def _schedule_remint(self, amount, start_day):
        rate = amount * RATE_PRECISION // REMINT_SECONDS
        self.remint_scheduled_total += amount
        self.remint_rate += rate
        self.rate_end[start_day + REMINT_DAYS] = self.rate_end.get(start_day + REMINT_DAYS, 0) + rate

    def _accrue(self, t):
        last = self.last_accrual_time
        if t <= last:
            return
        base = self.base_emission_until(t) - self.base_emission_until(last)
        remint = self.remint_rate * (t - last) // RATE_PRECISION
        self.last_accrual_time = t
        self.emitted_base = getattr(self, "emitted_base", 0) + base
        self.emitted_remint = getattr(self, "emitted_remint", 0) + remint
        self._distribute(base + remint)

    def base_emission_until(self, t):
        if t <= self.genesis_time:
            return 0
        elapsed = t - self.genesis_time
        era = elapsed // ERA_SECONDS
        total = 0
        for k in range(era):
            rk = INITIAL_REWARD_PER_MINUTE >> k
            if rk == 0:
                break
            total += rk * ERA_MINUTES
        if era < 256:
            rate = INITIAL_REWARD_PER_MINUTE >> era
            total += rate * (elapsed - era * ERA_SECONDS) // 60
        return min(total, MAX_BASE_EMISSION)
