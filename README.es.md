# Centvria (CTA) – Contrato ERC-20 para Arbitrum One

> Estado: compilado con Solidity 0.8.24, 15/15 pruebas de Foundry (incluida la de fuzz) y 73/73 en la simulación de Python.
> **Arbitrum One (red principal):** `0x2cf4e664deb19c5475fc38f42c4f11980a385d95`, desplegado el 7 de diciembre de 2026 (bloque 531201614) desde la génesis `0xA8Dac2460Bc2930964fc762B60D11e0E5E6413Bd`.
> Red de prueba Arbitrum Sepolia: `0xbd1a48f0f398df221b4a1204221860e6ddc8fb2e`.
> Para verificar el código en Arbiscan: `verification/centvria-standard-input-arbitrum-one.json` (Standard-Json-Input, v0.8.24+commit.e11b9ed9, licencia MIT).

## Archivos

| Archivo | Qué es |
|---|---|
| `src/Centvria.sol` | El contrato (Solidity 0.8.24). |
| `test/Centvria.t.sol` | Pruebas con Foundry. |
| `sim/centvria_model.py` | Copia 1 a 1 de la lógica del contrato en Python, para verificar la matemática. |
| `sim/test_model.py` | 73 verificaciones sobre el modelo, incluida una simulación aleatoria de ~250 años. |
| `sim/resultado_simulacion.txt` | Resultado de esas verificaciones (73/73 correctas). |
| `foundry.toml` | Configuración de Foundry. |

## Cómo funciona (resumen)

- **Tope:** 100.000.000 CTA, incluido un pre-mine de 1 CTA que va a la wallet génesis.
- **Emisión:** 23,78234398 CTA por minuto, calculada por tiempo. Halving cada 2.102.400 minutos (1.460 días).
  La emisión base llega al tope alrededor del año 107.
- **Staking:** la emisión se reparte entre quienes hacen staking, en proporción a lo bloqueado. Sin mínimo.
  Si nadie hace staking, se acumula y se reparte cuando alguien vuelve.
  `stake`, `unstake` y `claim` cobran las recompensas y renuevan el reloj del stake.
- **Regla de los 100 años:** cada wallet guarda sus depósitos agrupados por día (UTC). Al enviar salen primero
  los más viejos. A los 36.500 días un depósito que no se movió se quema. Enviarse CTA a uno mismo reinicia el reloj.
  Un stake que no se toca en 100 años también se quema, junto con sus recompensas sin cobrar.
- **Re-minado:** todo lo quemado (y las recompensas perdidas) se vuelve a emitir en forma pareja durante 1.825 días.
- **Sin recorrer wallets:** el contrato lleva totales globales por día, así que la quema de cada día cuesta lo mismo
  sin importar cuántas wallets haya.
- **Inmutable:** no tiene dueño ni funciones de administración.

## Cómo compilar y probar

Hace falta [Foundry](https://book.getfoundry.sh/getting-started/installation).

```bash
git clone https://github.com/centvria-org/centvria.git
cd centvria
forge install foundry-rs/forge-std --no-git
forge build
forge test -vv
```

La simulación en Python no necesita nada extra:

```bash
cd sim
python3 test_model.py
```

## Desplegar en la red de prueba (Arbitrum Sepolia)

```bash
forge create src/Centvria.sol:Centvria \
  --rpc-url https://sepolia-rollup.arbitrum.io/rpc \
  --private-key <CLAVE_DE_UNA_WALLET_DE_PRUEBA> \
  --constructor-args <DIRECCION_WALLET_GENESIS>
```

Usar solo una wallet de prueba, nunca la clave de una wallet con fondos reales.

## Puntos a tener en cuenta

1. **El primer staker se lleva lo acumulado.** Si pasan días sin nadie en staking, quien haga staking primero
   cobra toda la emisión acumulada. Conviene que el génesis haga staking enseguida del despliegue.
2. **Sincronización.** Cada operación procesa los días pendientes (hasta 400). Si la red pasa más de 400 días
   sin ninguna operación, alguien tiene que llamar a `sync(días)` antes de poder transferir.
3. **Saldo que baja sin transferencia.** Cuando un depósito cumple 100 años, `balanceOf` baja sin un evento en ese
   momento. El evento `Transfer` a `address(0)` se emite la próxima vez que esa wallet envía. Algunas wallets y
   exploradores pueden mostrar el saldo viejo hasta entonces. `totalSupply` se actualiza al sincronizar el día.
4. **Costo de las transferencias.** Es mayor que el de un ERC-20 común, porque se registran los depósitos por día.
   Una wallet que recibe en muchos días distintos y después envía todo junto consume varios depósitos en una sola
   operación.
5. **Redondeos.** Las divisiones enteras dejan "polvo" que no se emite (menos de 0,000001 CTA en 250 años simulados).
   Nunca hace que el supply supere los 100M.
6. **Contratos que guardan CTA** (pools, puentes, exchanges) quedan sujetos a la regla de los 100 años como cualquier wallet.
