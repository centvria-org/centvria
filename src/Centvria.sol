// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Centvria (CTA)
/// @notice Token ERC-20 para Arbitrum One con:
///   - Tope de 100.000.000 CTA (incluido un pre-mine de 1 CTA).
///   - Emisión por tiempo: 23,78234398 CTA por minuto, con halving cada 2.102.400 minutos.
///   - Staking: la emisión se reparte entre quienes hacen staking, en proporción a lo bloqueado.
///     Si nadie hace staking, la emisión se acumula y se reparte cuando alguien vuelve a hacerlo.
///   - Regla de los 100 años: todo CTA que no se mueve durante 36.500 días desde que fue
///     depositado se quema. Los depósitos se agrupan por día (UTC) y al enviar salen
///     primero los más viejos. Enviarse CTA a uno mismo reinicia el reloj.
///   - Re-minado: lo quemado se vuelve a emitir en forma pareja durante 1.825 días (5 años),
///     sumado a la emisión normal.
/// @dev Contrato inmutable: no tiene dueño ni funciones de administración.
contract Centvria {
    // ---------------------------------------------------------------------
    // Datos del token
    // ---------------------------------------------------------------------
    string public constant name = "Centvria";
    string public constant symbol = "CTA";
    uint8 public constant decimals = 18;

    // ---------------------------------------------------------------------
    // Constantes económicas
    // ---------------------------------------------------------------------
    uint256 public constant DAY = 86_400;
    uint256 public constant EXPIRY_DAYS = 36_500; // 100 años
    uint256 public constant REMINT_DAYS = 1_825; // 5 años
    uint256 public constant REMINT_SECONDS = REMINT_DAYS * DAY; // 157.680.000

    uint256 public constant ERA_MINUTES = 2_102_400; // halving cada ~4 años
    uint256 public constant ERA_SECONDS = ERA_MINUTES * 60; // 126.144.000
    uint256 public constant INITIAL_REWARD_PER_MINUTE = 23_782_343_980_000_000_000; // 23,78234398 CTA

    uint256 public constant MAX_SUPPLY = 100_000_000 ether;
    uint256 public constant PREMINE = 1 ether;
    uint256 public constant MAX_BASE_EMISSION = MAX_SUPPLY - PREMINE;

    uint256 private constant RATE_PRECISION = 1e27;
    uint256 private constant RPT_PRECISION = 1e18;

    /// @notice Máximo de días que una operación normal procesa automáticamente.
    ///         Si la red estuvo más días sin actividad, primero hay que llamar a sync().
    uint256 public constant MAX_AUTO_SYNC_DAYS = 400;

    // ---------------------------------------------------------------------
    // Estado ERC-20
    // ---------------------------------------------------------------------
    struct Lot {
        uint32 day; // día (UTC) del depósito
        uint224 amount; // CTA que quedan de ese depósito
    }

    uint256 private _totalSupply;
    mapping(address => uint256) private _rawBalance; // incluye lotes vencidos todavía no limpiados
    mapping(address => mapping(uint256 => Lot)) private _lots;
    mapping(address => uint256) private _lotHead; // índice del lote más viejo
    mapping(address => uint256) private _lotTail; // índice del próximo lote a crear
    mapping(address => mapping(address => uint256)) private _allowances;

    /// @notice CTA en wallets que fueron depositados en cada día y todavía no se movieron.
    mapping(uint256 => uint256) public walletDayTotal;

    // ---------------------------------------------------------------------
    // Estado de emisión, staking y re-minado
    // ---------------------------------------------------------------------
    struct StakeInfo {
        uint256 amount; // CTA bloqueados
        uint256 touchDay; // último día en que se movió el stake
        uint256 userRewardPerToken; // referencia para calcular recompensas
    }

    uint256 public immutable genesisTime;
    uint256 public immutable genesisDay;

    uint256 public lastSyncedDay; // último día cuyo inicio ya fue procesado
    uint256 public lastAccrualTime; // hasta cuándo se contabilizó la emisión
    uint256 public rewardPerToken; // recompensa acumulada por CTA en staking (x1e18)
    uint256 public pendingRewards; // emisión acumulada mientras nadie hacía staking
    uint256 public totalStaked;
    uint256 public remintRate; // CTA re-minados por segundo (x1e27)

    mapping(address => StakeInfo) public stakes;
    mapping(uint256 => uint256) public stakeDayTotal; // CTA en staking por día de último movimiento
    /// @dev Suma de (stake x rewardPerToken al moverse) por día. Permite calcular, al vencer un día,
    ///      cuántas recompensas sin cobrar tenían todos esos stakes, sin recorrerlos uno por uno.
    mapping(uint256 => uint256) public stakeDayWeight;
    mapping(uint256 => uint256) public remintRateEnd; // bajas de tasa programadas por día

    // ---------------------------------------------------------------------
    // Eventos y errores
    // ---------------------------------------------------------------------
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Staked(address indexed user, uint256 amount);
    event Unstaked(address indexed user, uint256 amount);
    event RewardsClaimed(address indexed user, uint256 amount);
    event DayExpired(uint256 indexed depositDay, uint256 walletAmount, uint256 stakedAmount, uint256 forfeitedRewards);

    error InsufficientBalance();
    error InsufficientAllowance();
    error InsufficientStake();
    error InvalidAddress();
    error SyncRequired(uint256 pendingDays);

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------
    constructor(address genesisWallet) {
        if (genesisWallet == address(0)) revert InvalidAddress();
        genesisTime = block.timestamp;
        genesisDay = block.timestamp / DAY;
        lastSyncedDay = block.timestamp / DAY;
        lastAccrualTime = block.timestamp;

        _totalSupply = PREMINE;
        _credit(genesisWallet, PREMINE, block.timestamp / DAY);
        emit Transfer(address(0), genesisWallet, PREMINE);
    }

    // ---------------------------------------------------------------------
    // ERC-20: lectura
    // ---------------------------------------------------------------------
    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    /// @notice Saldo disponible: excluye los depósitos que ya cumplieron 100 años.
    function balanceOf(address account) public view returns (uint256) {
        uint256 today = _today();
        uint256 expired;
        uint256 tail = _lotTail[account];
        for (uint256 i = _lotHead[account]; i < tail; ++i) {
            Lot memory lot = _lots[account][i];
            if (uint256(lot.day) + EXPIRY_DAYS > today) break;
            expired += lot.amount;
        }
        return _rawBalance[account] - expired;
    }

    function allowance(address owner, address spender) external view returns (uint256) {
        return _allowances[owner][spender];
    }

    /// @notice Lista los depósitos vigentes de una wallet (día UTC y cantidad).
    function lotsOf(address account) external view returns (uint256[] memory days_, uint256[] memory amounts) {
        uint256 head = _lotHead[account];
        uint256 tail = _lotTail[account];
        days_ = new uint256[](tail - head);
        amounts = new uint256[](tail - head);
        for (uint256 i = head; i < tail; ++i) {
            days_[i - head] = _lots[account][i].day;
            amounts[i - head] = _lots[account][i].amount;
        }
    }

    // ---------------------------------------------------------------------
    // ERC-20: escritura
    // ---------------------------------------------------------------------
    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (spender == address(0)) revert InvalidAddress();
        _allowances[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = _allowances[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            _allowances[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    // ---------------------------------------------------------------------
    // Staking
    // ---------------------------------------------------------------------
    /// @notice Bloquea CTA para recibir la emisión. Cobra las recompensas pendientes
    ///         y renueva el reloj de todo el stake.
    function stake(uint256 amount) external {
        _autoSync();
        uint256 today = _today();
        uint256 current = _settleAndRemove(msg.sender, today);
        _debit(msg.sender, amount, today);
        totalStaked += amount;
        _addToBucket(msg.sender, current + amount, today);
        emit Staked(msg.sender, amount);

        // Si había emisión acumulada sin stakers, se reparte ahora.
        if (pendingRewards > 0 && totalStaked > 0) {
            uint256 p = pendingRewards;
            pendingRewards = 0;
            _distribute(p);
        }
    }

    /// @notice Retira CTA del staking y cobra todas las recompensas.
    function unstake(uint256 amount) external {
        _autoSync();
        uint256 today = _today();
        uint256 current = _settleAndRemove(msg.sender, today);
        if (amount > current) revert InsufficientStake();
        totalStaked -= amount;
        _addToBucket(msg.sender, current - amount, today);
        if (amount > 0) {
            _credit(msg.sender, amount, today);
            emit Unstaked(msg.sender, amount);
        }
    }

    /// @notice Cobra las recompensas. Cuenta como movimiento: renueva el reloj del stake.
    function claim() external {
        _autoSync();
        uint256 today = _today();
        uint256 current = _settleAndRemove(msg.sender, today);
        _addToBucket(msg.sender, current, today);
    }

    /// @notice Recompensas sin cobrar (según el último estado sincronizado).
    function earned(address user) external view returns (uint256) {
        StakeInfo memory s = stakes[user];
        if (s.amount == 0 || _today() >= s.touchDay + EXPIRY_DAYS) return 0;
        return (s.amount * (rewardPerToken - s.userRewardPerToken)) / RPT_PRECISION;
    }

    /// @notice CTA en staking vigentes de un usuario (0 si su stake venció).
    function stakedOf(address user) external view returns (uint256) {
        StakeInfo memory s = stakes[user];
        if (_today() >= s.touchDay + EXPIRY_DAYS) return 0;
        return s.amount;
    }

    // ---------------------------------------------------------------------
    // Sincronización (cualquiera puede llamarla)
    // ---------------------------------------------------------------------
    /// @notice Procesa hasta "maxDays" días pendientes: emisión, quemas y re-minado.
    function sync(uint256 maxDays) external {
        uint256 today = _today();
        uint256 target = lastSyncedDay + maxDays;
        if (target > today) target = today;
        _syncTo(target);
    }

    // ---------------------------------------------------------------------
    // Internas: transferencias y depósitos
    // ---------------------------------------------------------------------
    function _transfer(address from, address to, uint256 amount) internal {
        if (to == address(0)) revert InvalidAddress();
        _autoSync();
        uint256 today = _today();
        if (amount > 0) {
            _debit(from, amount, today);
            _credit(to, amount, today); // si to == from, el reloj se reinicia
        }
        emit Transfer(from, to, amount);
    }

    /// @dev Saca CTA de una wallet: primero limpia lo vencido y después consume los depósitos más viejos.
    function _debit(address account, uint256 amount, uint256 today) internal {
        _pruneExpired(account, today);
        if (_rawBalance[account] < amount) revert InsufficientBalance();
        _rawBalance[account] -= amount;

        uint256 remaining = amount;
        uint256 head = _lotHead[account];
        while (remaining > 0) {
            Lot storage lot = _lots[account][head];
            uint256 lotAmount = lot.amount;
            uint256 take = lotAmount < remaining ? lotAmount : remaining;
            lot.amount -= uint224(take);
            walletDayTotal[lot.day] -= take;
            remaining -= take;
            if (lot.amount == 0) {
                delete _lots[account][head];
                ++head;
            }
        }
        _lotHead[account] = head;
    }

    /// @dev Agrega CTA a una wallet. Todo lo que entra el mismo día va al mismo depósito.
    function _credit(address account, uint256 amount, uint256 today) internal {
        uint256 tail = _lotTail[account];
        if (tail > _lotHead[account] && _lots[account][tail - 1].day == today) {
            _lots[account][tail - 1].amount += uint224(amount);
        } else {
            _lots[account][tail] = Lot(uint32(today), uint224(amount));
            _lotTail[account] = tail + 1;
        }
        _rawBalance[account] += amount;
        walletDayTotal[today] += amount;
    }

    /// @dev Borra los depósitos vencidos de una wallet. El total global ya se quemó al sincronizar.
    function _pruneExpired(address account, uint256 today) internal {
        uint256 head = _lotHead[account];
        uint256 tail = _lotTail[account];
        uint256 expired;
        while (head < tail) {
            Lot memory lot = _lots[account][head];
            if (uint256(lot.day) + EXPIRY_DAYS > today) break;
            expired += lot.amount;
            delete _lots[account][head];
            ++head;
        }
        if (expired > 0) {
            _lotHead[account] = head;
            _rawBalance[account] -= expired;
            emit Transfer(account, address(0), expired);
        }
    }

    // ---------------------------------------------------------------------
    // Internas: staking
    // ---------------------------------------------------------------------
    /// @dev Paga las recompensas del usuario y saca su stake del día en que estaba anotado.
    ///      Devuelve los CTA que tiene en staking (0 si su stake venció: ya se quemó al sincronizar).
    function _settleAndRemove(address user, uint256 today) internal returns (uint256 current) {
        StakeInfo storage s = stakes[user];
        current = s.amount;
        if (current == 0) return 0;
        if (today >= s.touchDay + EXPIRY_DAYS) {
            s.amount = 0;
            return 0;
        }
        uint256 owed = (current * (rewardPerToken - s.userRewardPerToken)) / RPT_PRECISION;
        stakeDayTotal[s.touchDay] -= current;
        stakeDayWeight[s.touchDay] -= current * s.userRewardPerToken;
        s.amount = 0;
        if (owed > 0) {
            _totalSupply += owed;
            _credit(user, owed, today);
            emit Transfer(address(0), user, owed);
            emit RewardsClaimed(user, owed);
        }
    }

    /// @dev Anota el stake del usuario en el día de hoy (reinicia su reloj de 100 años).
    function _addToBucket(address user, uint256 amount, uint256 today) internal {
        StakeInfo storage s = stakes[user];
        s.amount = amount;
        s.touchDay = today;
        s.userRewardPerToken = rewardPerToken;
        if (amount > 0) {
            stakeDayTotal[today] += amount;
            stakeDayWeight[today] += amount * rewardPerToken;
        }
    }

    function _distribute(uint256 amount) internal {
        if (amount == 0) return;
        if (totalStaked == 0) {
            pendingRewards += amount;
        } else {
            rewardPerToken += (amount * RPT_PRECISION) / totalStaked;
        }
    }

    // ---------------------------------------------------------------------
    // Internas: sincronización, emisión, quemas y re-minado
    // ---------------------------------------------------------------------
    function _autoSync() internal {
        uint256 today = _today();
        uint256 pendingDays = today - lastSyncedDay;
        if (pendingDays > MAX_AUTO_SYNC_DAYS) revert SyncRequired(pendingDays);
        _syncTo(today);
    }

    function _syncTo(uint256 target) internal {
        uint256 day = lastSyncedDay;
        while (day < target) {
            ++day;
            _accrue(day * DAY);

            uint256 down = remintRateEnd[day];
            if (down > 0) remintRate -= down;

            if (day >= genesisDay + EXPIRY_DAYS) {
                uint256 depositDay = day - EXPIRY_DAYS;
                uint256 walletAmt = walletDayTotal[depositDay];
                uint256 stakedAmt = stakeDayTotal[depositDay];
                uint256 forfeited;
                if (stakedAmt > 0) {
                    // Recompensas sin cobrar de todos los stakes de ese día: se pierden y se re-emiten.
                    forfeited = (rewardPerToken * stakedAmt - stakeDayWeight[depositDay]) / RPT_PRECISION;
                    totalStaked -= stakedAmt;
                    stakeDayTotal[depositDay] = 0;
                    stakeDayWeight[depositDay] = 0;
                }
                if (walletAmt > 0) walletDayTotal[depositDay] = 0;
                uint256 burned = walletAmt + stakedAmt;
                if (burned > 0) _totalSupply -= burned;
                if (burned + forfeited > 0) {
                    _scheduleRemint(burned + forfeited, day);
                    emit DayExpired(depositDay, walletAmt, stakedAmt, forfeited);
                }
            }
        }
        lastSyncedDay = day;
        if (day == _today()) _accrue(block.timestamp);
    }

    /// @dev Programa el re-minado de "amount" en forma pareja durante 5 años desde el inicio de "startDay".
    function _scheduleRemint(uint256 amount, uint256 startDay) internal {
        // Siempre se llama parado justo en el inicio de "startDay" (dentro de la sincronización).
        uint256 rate = (amount * RATE_PRECISION) / REMINT_SECONDS;
        remintRate += rate;
        remintRateEnd[startDay + REMINT_DAYS] += rate;
    }

    /// @dev Contabiliza la emisión (base + re-minado) hasta el instante "t" y la reparte.
    function _accrue(uint256 t) internal {
        uint256 last = lastAccrualTime;
        if (t <= last) return;
        uint256 base = _baseEmissionUntil(t) - _baseEmissionUntil(last);
        uint256 remint = (remintRate * (t - last)) / RATE_PRECISION;
        lastAccrualTime = t;
        _distribute(base + remint);
    }

    /// @notice Emisión base acumulada desde el génesis hasta el instante "t" (con halvings y tope).
    function _baseEmissionUntil(uint256 t) internal view returns (uint256 total) {
        if (t <= genesisTime) return 0;
        uint256 elapsed = t - genesisTime;
        uint256 era = elapsed / ERA_SECONDS;
        for (uint256 k = 0; k < era; ++k) {
            uint256 rk = INITIAL_REWARD_PER_MINUTE >> k;
            if (rk == 0) break;
            total += rk * ERA_MINUTES;
        }
        if (era < 256) {
            uint256 rate = INITIAL_REWARD_PER_MINUTE >> era;
            total += (rate * (elapsed - era * ERA_SECONDS)) / 60;
        }
        if (total > MAX_BASE_EMISSION) total = MAX_BASE_EMISSION;
    }

    function baseEmissionUntil(uint256 t) external view returns (uint256) {
        return _baseEmissionUntil(t);
    }

    function _today() internal view returns (uint256) {
        return block.timestamp / DAY;
    }
}
