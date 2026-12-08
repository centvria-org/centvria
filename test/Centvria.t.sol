// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Centvria} from "../src/Centvria.sol";

/// Pruebas con Foundry. Correr con: forge test -vv
contract CentvriaTest is Test {
    Centvria cta;

    address genesis = makeAddr("genesis");
    address juan = makeAddr("juan");
    address ana = makeAddr("ana");
    address beto = makeAddr("beto");

    uint256 constant DAY = 86_400;
    uint256 constant YEAR = 365 * DAY;
    uint256 constant EXPIRY = 36_500 * DAY;
    uint256 constant R0 = 23_782_343_980_000_000_000;

    function setUp() public {
        vm.warp(1_800_000_000 / DAY * DAY + 3_600); // génesis a la 1:00 UTC
        cta = new Centvria(genesis);
    }

    // --- helpers ---------------------------------------------------------
    /// Avanza el tiempo sincronizando de a tramos (como haría la red con actividad).
    function advance(uint256 secs) internal {
        uint256 target = block.timestamp + secs;
        while (block.timestamp < target) {
            uint256 next = block.timestamp + 300 * DAY;
            vm.warp(next < target ? next : target);
            cta.sync(400);
        }
    }

    /// El génesis hace staking de su 1 CTA, espera un día y cobra: así hay CTA para repartir.
    function fundGenesis() internal {
        vm.prank(genesis);
        cta.stake(1 ether);
        advance(DAY);
        vm.prank(genesis);
        cta.claim();
    }

    // --- datos básicos -----------------------------------------------------
    function test_DatosBasicos() public view {
        assertEq(cta.name(), "Centvria");
        assertEq(cta.symbol(), "CTA");
        assertEq(cta.decimals(), 18);
        assertEq(cta.totalSupply(), 1 ether);
        assertEq(cta.balanceOf(genesis), 1 ether);
    }

    // --- emisión y halving -------------------------------------------------
    function test_EmisionPorMinuto() public view {
        uint256 t0 = cta.genesisTime();
        assertEq(cta.baseEmissionUntil(t0 + 60), R0);
    }

    function test_PrimerHalvingCasi50M() public view {
        uint256 t0 = cta.genesisTime();
        uint256 e1 = cta.baseEmissionUntil(t0 + cta.ERA_SECONDS());
        assertApproxEqAbs(e1, 50_000_000 ether, 0.1 ether);
        uint256 m = cta.baseEmissionUntil(t0 + cta.ERA_SECONDS() + 60) - e1;
        assertEq(m, R0 / 2);
    }

    function test_TopeDeEmision() public view {
        uint256 t0 = cta.genesisTime();
        assertEq(cta.baseEmissionUntil(t0 + 400 * YEAR), 100_000_000 ether - 1 ether);
    }

    // --- staking -----------------------------------------------------------
    function test_AcumulaSinStakersYPagaAlPrimero() public {
        advance(10 * DAY);
        assertApproxEqAbs(cta.pendingRewards(), R0 * 14_400, 1e6);
        vm.prank(genesis);
        cta.stake(1 ether);
        vm.prank(genesis);
        cta.claim();
        assertApproxEqAbs(cta.balanceOf(genesis), R0 * 14_400, 1e6);
    }

    function test_RepartoProporcional() public {
        fundGenesis();
        vm.startPrank(genesis);
        cta.transfer(ana, 100 ether);
        cta.transfer(beto, 300 ether);
        vm.stopPrank();
        vm.prank(genesis);
        cta.unstake(1 ether); // el génesis sale del staking

        vm.prank(ana);
        cta.stake(100 ether);
        vm.prank(beto);
        cta.stake(300 ether);

        advance(DAY);
        vm.prank(ana);
        cta.claim();
        vm.prank(beto);
        cta.claim();
        uint256 a = cta.balanceOf(ana);
        uint256 b = cta.balanceOf(beto);
        assertApproxEqRel(b, a * 3, 1e9); // 1:3
        assertApproxEqAbs(a + b, R0 * 1440, 1e9); // un día de emisión
    }

    // --- regla de los 100 años --------------------------------------------
    function test_MismoDiaUnSoloDeposito() public {
        fundGenesis();
        vm.startPrank(genesis);
        cta.transfer(juan, 60 ether);
        cta.transfer(juan, 40 ether);
        vm.stopPrank();
        (uint256[] memory d, uint256[] memory a) = cta.lotsOf(juan);
        assertEq(d.length, 1);
        assertEq(a[0], 100 ether);
    }

    function test_EjemploJuan_FIFO() public {
        fundGenesis();
        vm.prank(genesis);
        cta.transfer(juan, 100 ether); // año 0
        advance(30 * YEAR);
        vm.prank(genesis);
        cta.transfer(juan, 50 ether); // año 30
        advance(69 * YEAR); // año 99
        vm.prank(juan);
        cta.transfer(ana, 120 ether); // salen 100 del año 0 y 20 del año 30
        (, uint256[] memory a) = cta.lotsOf(juan);
        assertEq(a.length, 1);
        assertEq(a[0], 30 ether);
        assertEq(cta.balanceOf(juan), 30 ether);
    }

    function test_QuemaAlDia36500() public {
        fundGenesis();
        vm.prank(genesis);
        cta.transfer(juan, 1_825 ether);
        uint256 depDay = block.timestamp / DAY;

        advance((depDay + 36_500 - 1) * DAY + 10 - block.timestamp);
        assertEq(cta.balanceOf(juan), 1_825 ether);

        advance(DAY);
        assertEq(cta.balanceOf(juan), 0);
        assertGt(cta.remintRate(), 0);

        vm.prank(juan);
        vm.expectRevert(Centvria.InsufficientBalance.selector);
        cta.transfer(ana, 1);
    }

    function test_EnvioAUnoMismoReiniciaElReloj() public {
        fundGenesis();
        vm.prank(genesis);
        cta.transfer(beto, 10 ether);
        advance(99 * YEAR);
        vm.prank(beto);
        cta.transfer(beto, 10 ether);
        advance(2 * YEAR); // 101 años desde el primer depósito
        assertEq(cta.balanceOf(beto), 10 ether);
    }

    function test_ReMinadoDuraCincoAnios() public {
        fundGenesis();
        vm.prank(genesis);
        cta.transfer(juan, 1_825 ether);
        advance(EXPIRY + DAY);
        assertGt(cta.remintRate(), 0);
        advance(1_825 * DAY + 2 * DAY);
        assertEq(cta.remintRate(), 0);
    }

    function test_StakeSinTocar100AniosSeQuema() public {
        fundGenesis();
        vm.prank(genesis);
        cta.transfer(ana, 500 ether);
        vm.prank(ana);
        cta.stake(500 ether);
        advance(EXPIRY + DAY);

        assertEq(cta.stakedOf(ana), 0);
        assertEq(cta.earned(ana), 0);
        vm.prank(ana);
        vm.expectRevert(Centvria.InsufficientStake.selector);
        cta.unstake(1);
    }

    function test_CobrarRenuevaElRelojDelStake() public {
        fundGenesis();
        vm.prank(genesis);
        cta.transfer(ana, 500 ether);
        vm.prank(ana);
        cta.stake(500 ether);
        advance(99 * YEAR);
        vm.prank(ana);
        cta.claim();
        advance(2 * YEAR);
        assertEq(cta.stakedOf(ana), 500 ether);
    }

    // --- sincronización ----------------------------------------------------
    function test_SinActividadMuchosDiasPideSync() public {
        vm.warp(block.timestamp + 500 * DAY);
        vm.prank(genesis);
        vm.expectRevert(abi.encodeWithSelector(Centvria.SyncRequired.selector, uint256(500)));
        cta.transfer(ana, 1);
        cta.sync(500);
        vm.prank(genesis);
        cta.transfer(ana, 1);
        assertEq(cta.balanceOf(ana), 1);
    }

    // --- fuzz: el supply nunca supera 100M ----------------------------------
    function testFuzz_SupplyNuncaSupera100M(uint256 seed) public {
        fundGenesis();
        address[3] memory users = [juan, ana, beto];
        for (uint256 i = 0; i < 40; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            advance((seed % 900 + 1) * DAY);
            address u = i % 4 == 0 ? genesis : users[seed % 3];
            uint256 bal = cta.balanceOf(u);
            vm.startPrank(u);
            if (seed % 5 == 0 && bal > 0) cta.stake(bal / 2);
            else if (seed % 5 == 1) cta.claim();
            else if (bal > 0) cta.transfer(users[(seed >> 8) % 3], bal / 3);
            vm.stopPrank();
            assertLe(cta.totalSupply(), 100_000_000 ether);
        }
    }
}
