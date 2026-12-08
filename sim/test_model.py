"""Escenarios de prueba sobre el modelo Python del contrato."""
from centvria_model import *

T0 = 1_800_000_000  # algún momento de 2027
T0 = (T0 // DAY) * DAY + 3_600  # génesis a la 1:00 UTC
YEAR = 365 * DAY
G, JUAN, ANA, BETO = "genesis", "juan", "ana", "beto"
results = []


def check(name, cond, detail=""):
    results.append((name, bool(cond), detail))


def advance(c, seconds):
    target = c.now + seconds
    while c.now < target:
        c.warp(min(target, c.now + 300 * DAY))
        c.sync(400)


def cta(x):
    return x / ETHER


def invariant(c, label):
    """Supply = saldos vigentes + stakes vigentes (todo sincronizado)."""
    c.sync(10**9)
    wallets = sum(c.balance_of(a) for a in c.lots)
    staked = sum(s["amount"] for u, s in c.stakes.items() if not (s["amount"] > 0 and c.today() >= s["touch"] + EXPIRY_DAYS))
    check(f"invariante supply [{label}]", c.total_supply == wallets + staked,
          f"supply={cta(c.total_supply)} wallets={cta(wallets)} staked={cta(staked)}")
    check(f"totalStaked coincide [{label}]", c.total_staked == staked)
    # Conservación: todo lo emitido está cobrado, pendiente de cobro o fue quemado/perdido
    unclaimed = sum(s["amount"] * (c.reward_per_token - s["urpt"]) // RPT_PRECISION
                    for u, s in c.stakes.items() if s["amount"] > 0 and c.today() < s["touch"] + EXPIRY_DAYS)
    emitted = c.emitted_base + c.emitted_remint
    accounted = c.claimed_total + unclaimed + c.pending_rewards + c.forfeited_total
    check(f"emisión contabilizada [{label}]", 0 <= emitted - accounted <= 10**12,
          f"diferencia (polvo de redondeo) = {emitted - accounted} wei")
    check(f"tope 100M [{label}]", c.total_supply <= MAX_SUPPLY, cta(c.total_supply))


# 1) Emisión base y halving ------------------------------------------------
c = Centvria(G, T0)
e1 = c.base_emission_until(T0 + ERA_SECONDS)
check("1er halving ≈ 50M", abs(cta(e1) - 50_000_000) < 0.1, f"{cta(e1):,.6f}")
e2 = c.base_emission_until(T0 + 2 * ERA_SECONDS) - e1
check("2da era ≈ 25M", abs(cta(e2) - 25_000_000) < 0.1, f"{cta(e2):,.6f}")
m1 = c.base_emission_until(T0 + 60)
check("1 minuto = 23,78234398", m1 == INITIAL_REWARD_PER_MINUTE, cta(m1))
m_after = c.base_emission_until(T0 + ERA_SECONDS + 60) - e1
check("1 min después del halving = 11,89117199", m_after == INITIAL_REWARD_PER_MINUTE // 2, cta(m_after))
einf = c.base_emission_until(T0 + 400 * YEAR)
check("emisión total nunca supera 99.999.999 (100M - pre-mine)", einf <= MAX_BASE_EMISSION, f"{cta(einf):,.6f}")
cap_year = next(y for y in range(1, 400) if c.base_emission_until(T0 + y * YEAR) >= MAX_BASE_EMISSION)
check("año en que se llega al tope", True, f"año {cap_year}")

# 2) Staking proporcional + acumulación sin stakers ------------------------
c = Centvria(G, T0)
c.transfer(G, ANA, PREMINE)  # Ana recibe el CTA del pre-mine
advance(c, 10 * DAY)  # 10 días sin nadie en staking
check("emisión acumulada sin stakers (10 días)", abs(cta(c.pending_rewards) - 23.78234398 * 14_400) < 1e-6,
      f"{cta(c.pending_rewards):,.6f}")
c.stake(ANA, PREMINE)
c.claim(ANA)
got = c.balance_of(ANA)
check("primer staker recibe lo acumulado", abs(cta(got) - 23.78234398 * 14_400) < 1e-6, f"{cta(got):,.6f}")
# Beto recibe 300 CTA y hace staking; Ana stakea 100 => 1:3
c.transfer(ANA, BETO, 300 * ETHER)
c.unstake(ANA, 0)
c.stake(ANA, 99 * ETHER)  # Ana: 1 + 99 = 100
c.stake(BETO, 300 * ETHER)
c.claim(ANA); c.claim(BETO)
a0, b0 = c.balance_of(ANA), c.balance_of(BETO)
advance(c, 1 * DAY)
c.claim(ANA); c.claim(BETO)
da, db = c.balance_of(ANA) - a0, c.balance_of(BETO) - b0
check("reparto proporcional 1:3", abs(db / da - 3) < 1e-9, f"Ana={cta(da):,.4f} Beto={cta(db):,.4f}")
check("un día de emisión ≈ 34.246,575", abs(cta(da + db) - 23.78234398 * 1440) < 1e-6, f"{cta(da + db):,.6f}")
invariant(c, "staking")

# 3) Depósitos por día, FIFO, envío a uno mismo, quema a los 100 años ------
c = Centvria(G, T0)
c.stake(G, PREMINE)
advance(c, DAY)
c.claim(G)  # genesis cobra emisión para tener fondos
c.transfer(G, JUAN, 60 * ETHER)
c.transfer(G, JUAN, 40 * ETHER)  # mismo día => mismo depósito
check("mismo día = un solo depósito", len(c.lots[JUAN]) == 1 and c.lots[JUAN][0][1] == 100 * ETHER, c.lots[JUAN])
advance(c, 30 * YEAR)
c.transfer(G, JUAN, 50 * ETHER)
check("Juan: 2 depósitos (año 0 y año 30)", len(c.lots[JUAN]) == 2, c.lots[JUAN])
advance(c, 69 * YEAR)  # año 99
c.transfer(JUAN, ANA, 120 * ETHER)
check("FIFO: le quedan 30 CTA del año 30", c.lots[JUAN] == [[c.lots[JUAN][0][0], 30 * ETHER]] and c.balance_of(JUAN) == 30 * ETHER,
      c.lots[JUAN])
# Beto recibe 10 CTA y se los manda a sí mismo a los 99 años => reinicia
c.transfer(G, BETO, 10 * ETHER)
beto_day = c.today()
advance(c, 99 * YEAR)
c.transfer(BETO, BETO, 10 * ETHER)
check("envío a uno mismo reinicia el reloj", c.lots[BETO][0][0] == c.today(), c.lots[BETO])
advance(c, 2 * YEAR)  # ahora Beto pasó 101 años desde el depósito original
check("Beto sigue teniendo 10 CTA", c.balance_of(BETO) == 10 * ETHER, cta(c.balance_of(BETO)))
invariant(c, "FIFO")

# Juan: los 30 CTA del año 30 vencen en el año 130 (estamos en ~año 200 => ya vencieron)
check("los 30 CTA de Juan se quemaron", c.balance_of(JUAN) == 0, cta(c.balance_of(JUAN)))

# 4) Quema exacta al día 36.500 y re-minado de 5 años --------------------------
c = Centvria(G, T0)
c.stake(G, PREMINE)
advance(c, DAY)
c.claim(G)
c.transfer(G, JUAN, 1_825 * ETHER)
dep_day = c.today()
c.stake(ANA, 0)  # no hace nada
# avanzar justo hasta un día antes del vencimiento
advance(c, (dep_day + EXPIRY_DAYS - 1) * DAY + 10 - c.now)
check("día 36.499: Juan todavía tiene 1.825", c.balance_of(JUAN) == 1_825 * ETHER)
burned_before = c.burned_total
remint_before = c.emitted_remint
advance(c, DAY)
check("día 36.500: se quema", c.balance_of(JUAN) == 0)
burned = c.burned_total - burned_before
check("cantidad quemada incluye los 1.825 de Juan", burned >= 1_825 * ETHER, f"{cta(burned):,.4f}")
advance(c, REMINT_DAYS * DAY + 2 * DAY)
remint_done = c.emitted_remint - remint_before
check("re-minado total ≈ lo quemado", abs(remint_done - c.remint_scheduled_total) <= 10**6,
      f"quemado={cta(c.remint_scheduled_total):,.6f} re-minado={cta(remint_done):,.6f}")
check("después de 5 años la tasa de re-minado vuelve a 0", c.remint_rate == 0, c.remint_rate)
invariant(c, "re-minado")

# 5) Stake que no se toca en 100 años se quema -------------------------------
c = Centvria(G, T0)
c.stake(G, PREMINE)
advance(c, DAY)
c.claim(G)
c.transfer(G, ANA, 500 * ETHER)
c.stake(ANA, 500 * ETHER)
ana_day = c.today()
advance(c, (ana_day + EXPIRY_DAYS) * DAY + 10 - c.now)
check("stake de Ana vencido: sale del total en staking", c.stake_day_total.get(ana_day, 0) == 0)
check("recompensas de Ana perdidas van a re-minado automáticamente", c.forfeited_total > 0, f"{cta(c.forfeited_total):,.2f} CTA")
c.claim(ANA)
check("Ana no cobra nada", c.balance_of(ANA) == 0)
try:
    c.unstake(ANA, 1)
    check("Ana no puede retirar el stake quemado", False)
except Revert:
    check("Ana no puede retirar el stake quemado", True)
invariant(c, "stake vencido")

# 6) Simulación larga: 300 años con actividad aleatoria ----------------------
import random
random.seed(7)
c = Centvria(G, T0)
users = [f"u{i}" for i in range(12)]
c.stake(G, PREMINE)
advance(c, DAY); c.claim(G)
c.transfer(G, "dormido", 1_000 * ETHER)   # nunca vuelve a moverse
c.transfer(G, "staker_dormido", 2_000 * ETHER)
c.stake("staker_dormido", 2_000 * ETHER)    # nunca vuelve a tocar su stake
minted_claims = 0
for step in range(3_000):
    advance(c, random.randint(1, 60) * DAY)
    u = random.choice(users + [G])
    op = random.random()
    try:
        if op < 0.35:
            to = random.choice(users)
            amt = c.balance_of(u) * random.randint(1, 100) // 100
            c.transfer(u, to, amt)
        elif op < 0.55:
            c.stake(u, c.balance_of(u) * random.randint(1, 100) // 100)
        elif op < 0.65:
            s = c._s(u)
            c.unstake(u, s["amount"] * random.randint(1, 100) // 100 if s["amount"] else 0)
        elif op < 0.85:
            c.claim(u)
        # el resto: no hace nada (deja envejecer los depósitos)
    except Revert:
        pass
    if step % 500 == 0:
        invariant(c, f"aleatorio paso {step}")
invariant(c, "aleatorio final")
years = (c.now - T0) / YEAR
check("wallet dormida se quemó", c.balance_of("dormido") == 0)
check("stake dormido se quemó y sus recompensas se re-emitieron", c.forfeited_total > 0, f"{cta(c.forfeited_total):,.2f} CTA")
check("hubo quemas y re-minado en la simulación", c.burned_total > 0 and c.emitted_remint > 0)
check("simulación aleatoria", True,
      f"{years:.0f} años, supply={cta(c.total_supply):,.2f}, quemado={cta(c.burned_total):,.2f}, re-minado={cta(c.emitted_remint):,.2f}")

ok = sum(1 for _, r, _ in results if r)
for n, r, d in results:
    print(("OK  " if r else "FALLA") + " " + n + (f"  -> {d}" if d != "" else ""))
print(f"\n{ok}/{len(results)} verificaciones correctas")
