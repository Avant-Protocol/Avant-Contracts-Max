// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeployNewProductV2} from "../script/DeployNewProductV2.s.sol";
import {IPriceStorage} from "../src/interfaces/IPriceStorage.sol";
import {RequestsManagerV2} from "../src/RequestsManagerV2.sol";
import {SimpleToken} from "../src/SimpleToken.sol";

contract MockAvPrime is ERC20 {
    constructor() ERC20("avPRIME", "avPRIME") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Offline verification test for the avPRIMEx (Ethereum) full-stack V2 deployment.
///         Run under FOUNDRY_PROFILE=artifact-deploy so the simulator accepts the cancun-built
///         vendored PriceStorage / ERC1967Proxy artifacts.
contract DeployAvPrimeV2Test is Test {
    address constant AVPRIME = 0xfC570b5A9509cDfF843cc587bbb29cD6b0cacAf3;
    address constant TREASURY = 0xB6EbE02C696ef9794DDddCded700dB8A58043117;
    address constant SERVICE_WALLET = 0xAF6fd55A83B0F85b4f330E2B25512C2b669786D2;
    address constant FORDEFI = 0xd4d23209aaE8630bf386b7393763a5b7865e57cb;

    bytes32 constant SERVICE_ROLE = keccak256("SERVICE_ROLE");
    bytes32 constant DEFAULT_ADMIN_ROLE = 0x00;

    DeployNewProductV2 script;
    MockAvPrime avPrime;
    address deployer;

    SimpleToken issueToken;
    address priceStorage;
    RequestsManagerV2 manager;

    function setUp() public {
        vm.chainId(1);

        MockAvPrime impl = new MockAvPrime();
        vm.etch(AVPRIME, address(impl).code);
        avPrime = MockAvPrime(AVPRIME);

        uint256 pk = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
        deployer = vm.addr(pk);
        vm.deal(deployer, 10 ether);

        vm.setEnv("PRIVATE_KEY", vm.toString(bytes32(pk)));
        vm.setEnv("PRODUCT", "avPRIME");
        vm.setEnv("NETWORK", "ethereum");

        uint64 startNonce = vm.getNonce(deployer);
        script = new DeployNewProductV2();
        script.run();

        // Deterministic CREATE ordering inside DeployNewProductV2.run():
        // +0: SimpleToken impl, +1: SimpleToken proxy,
        // +2: PriceStorage impl, +3: PriceStorage proxy, +4: ps.grantRole,
        // +5: RequestsManagerV2, +6..+8: role grants.
        issueToken = SimpleToken(vm.computeCreateAddress(deployer, startNonce + 1));
        priceStorage = vm.computeCreateAddress(deployer, startNonce + 3);
        manager = RequestsManagerV2(vm.computeCreateAddress(deployer, startNonce + 5));
    }

    function test_TokenMetadataAndRoles() public view {
        assertEq(issueToken.name(), "avPRIME MAX");
        assertEq(issueToken.symbol(), "avPRIMEx");
        assertEq(issueToken.decimals(), 18);
        assertTrue(issueToken.hasRole(SERVICE_ROLE, address(manager)));
        assertTrue(issueToken.hasRole(DEFAULT_ADMIN_ROLE, deployer));
    }

    function test_PriceStorage_LegacyAbiAndConfig() public {
        assertEq(_readUint(priceStorage, "upperBoundPercentage()"), 0.05 ether);
        assertEq(_readUint(priceStorage, "lowerBoundPercentage()"), 0.33 ether);
        assertTrue(_hasRole(priceStorage, SERVICE_ROLE, SERVICE_WALLET));
        assertTrue(_hasRole(priceStorage, DEFAULT_ADMIN_ROLE, deployer));

        vm.prank(SERVICE_WALLET);
        (bool ok,) = priceStorage.call(abi.encodeWithSignature("setPrice(bytes32,uint256)", bytes32("init"), 1 ether));
        assertTrue(ok, "legacy uint256 setPrice must succeed");

        (uint128 price,) = IPriceStorage(priceStorage).lastPrice();
        assertEq(price, 1 ether);
    }

    function test_Manager_WiringAndPausedOnDeploy() public view {
        assertEq(manager.ISSUE_TOKEN_ADDRESS(), address(issueToken));
        assertEq(address(manager.PRICE_STORAGE()), priceStorage);
        assertEq(manager.treasuryAddress(), TREASURY);
        assertTrue(manager.allowedTokens(address(avPrime)));
        assertEq(manager.burnRequestTTL(), 30 days);
        assertEq(manager.burnCancelWindow(), 30 days);
        assertEq(manager.mintRequestTTL(), 1 days);
        assertTrue(manager.paused(), "manager must deploy paused");
        assertTrue(manager.hasRole(SERVICE_ROLE, SERVICE_WALLET));
        assertTrue(manager.hasRole(manager.PAUSER_ROLE(), SERVICE_WALLET));
        assertTrue(manager.hasRole(DEFAULT_ADMIN_ROLE, deployer));
    }

    function test_EndToEnd_MintBurnAndAdminHandoff() public {
        // 1. Hand off DEFAULT_ADMIN_ROLE on all three contracts to Fordefi
        vm.startPrank(deployer);
        issueToken.beginDefaultAdminTransfer(FORDEFI);
        (bool a,) = priceStorage.call(abi.encodeWithSignature("beginDefaultAdminTransfer(address)", FORDEFI));
        assertTrue(a);
        manager.beginDefaultAdminTransfer(FORDEFI);
        vm.stopPrank();

        vm.warp(block.timestamp + 1 days + 1);
        vm.startPrank(FORDEFI);
        issueToken.acceptDefaultAdminTransfer();
        (bool b,) = priceStorage.call(abi.encodeWithSignature("acceptDefaultAdminTransfer()"));
        assertTrue(b);
        manager.acceptDefaultAdminTransfer();
        vm.stopPrank();

        assertTrue(issueToken.hasRole(DEFAULT_ADMIN_ROLE, FORDEFI));
        assertTrue(_hasRole(priceStorage, DEFAULT_ADMIN_ROLE, FORDEFI));
        assertTrue(manager.hasRole(DEFAULT_ADMIN_ROLE, FORDEFI));

        // 2. Treasury approves manager for avPRIME withdrawals
        vm.prank(TREASURY);
        avPrime.approve(address(manager), type(uint256).max);

        // 3. Price bot sets initial price = 1.00
        vm.prank(SERVICE_WALLET);
        (bool seeded,) =
            priceStorage.call(abi.encodeWithSignature("setPrice(bytes32,uint256)", keccak256("seed"), 1 ether));
        assertTrue(seeded);

        // 4. Fordefi unpauses manager
        vm.prank(FORDEFI);
        manager.unpause();
        assertFalse(manager.paused());

        // 5. Smoke test mint & burn
        address marko = makeAddr("marko");
        uint256 depositAmount = 100_000 ether;
        avPrime.mint(marko, depositAmount);

        vm.startPrank(marko);
        avPrime.approve(address(manager), depositAmount);
        manager.requestMint(address(avPrime), depositAmount);
        vm.stopPrank();

        uint256 mintId = manager.mintRequestsCounter() - 1;
        vm.prank(SERVICE_WALLET);
        manager.completeMint(mintId);

        assertEq(issueToken.balanceOf(marko), depositAmount);
        assertEq(avPrime.balanceOf(TREASURY), depositAmount);

        vm.startPrank(marko);
        issueToken.approve(address(manager), depositAmount);
        manager.requestBurn(depositAmount, address(avPrime));
        vm.stopPrank();

        uint256 burnId = manager.burnRequestsCounter() - 1;
        vm.prank(SERVICE_WALLET);
        manager.completeBurn(burnId);

        assertEq(issueToken.balanceOf(marko), 0);
        assertEq(avPrime.balanceOf(marko), depositAmount);
    }

    function _readUint(address target, string memory sig) internal view returns (uint256) {
        (bool ok, bytes memory data) = target.staticcall(abi.encodeWithSignature(sig));
        require(ok, "staticcall failed");
        return abi.decode(data, (uint256));
    }

    function _hasRole(address target, bytes32 role, address account) internal view returns (bool) {
        (bool ok, bytes memory data) =
            target.staticcall(abi.encodeWithSignature("hasRole(bytes32,address)", role, account));
        require(ok, "hasRole failed");
        return abi.decode(data, (bool));
    }
}
