// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {DeployNewProductV2} from "../script/DeployNewProductV2.s.sol";
import {IPriceStorage} from "../src/interfaces/IPriceStorage.sol";
import {RequestsManagerV2} from "../src/RequestsManagerV2.sol";
import {SimpleToken} from "../src/SimpleToken.sol";

contract MockAvkBtc is ERC20 {
    constructor() ERC20("avkBTC", "avkBTC") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract DeployAvkBtcPlusV2Test is Test {
    address constant AVKBTC = 0x8c4774fC52477fE4bDB46a5189bFeccA64BAD5f2;
    address constant TREASURY = 0x28fa233FF13e00CCf68E924Eb8F137E041ED4231;
    address constant SERVICE_WALLET = 0x18cd66C419B89E3204E9C53FBd167244485975B5;
    address constant FORDEFI = 0xd4d23209aaE8630bf386b7393763a5b7865e57cb;

    bytes32 constant SERVICE_ROLE = keccak256("SERVICE_ROLE");
    bytes32 constant DEFAULT_ADMIN_ROLE = 0x00;

    DeployNewProductV2 script;
    MockAvkBtc avkBtc;
    address deployer;

    SimpleToken issueToken;
    address priceStorage;
    RequestsManagerV2 manager;

    function setUp() public {
        vm.chainId(57073);

        MockAvkBtc impl = new MockAvkBtc();
        vm.etch(AVKBTC, address(impl).code);
        avkBtc = MockAvkBtc(AVKBTC);

        uint256 pk = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
        deployer = vm.addr(pk);
        vm.deal(deployer, 10 ether);

        uint64 startNonce = vm.getNonce(deployer);
        script = new DeployNewProductV2();
        script.runFor("avkBTCplus", "ink", pk);

        issueToken = SimpleToken(vm.computeCreateAddress(deployer, startNonce + 1));
        priceStorage = vm.computeCreateAddress(deployer, startNonce + 3);
        manager = RequestsManagerV2(vm.computeCreateAddress(deployer, startNonce + 5));
    }

    function test_TokenMetadataAndRoles() public view {
        assertEq(issueToken.name(), "avkBTC PLUS");
        assertEq(issueToken.symbol(), "avkBTC+");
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
        assertTrue(manager.allowedTokens(address(avkBtc)));
        assertEq(manager.burnRequestTTL(), 30 days);
        assertEq(manager.burnCancelWindow(), 30 days);
        assertEq(manager.mintRequestTTL(), 1 days);
        assertTrue(manager.paused(), "manager must deploy paused");
        assertTrue(manager.hasRole(SERVICE_ROLE, SERVICE_WALLET));
        assertTrue(manager.hasRole(manager.PAUSER_ROLE(), SERVICE_WALLET));
        assertTrue(manager.hasRole(DEFAULT_ADMIN_ROLE, deployer));
    }

    function test_EndToEnd_MintBurnAndAdminHandoff() public {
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

        vm.prank(TREASURY);
        avkBtc.approve(address(manager), type(uint256).max);

        vm.prank(SERVICE_WALLET);
        (bool seeded,) =
            priceStorage.call(abi.encodeWithSignature("setPrice(bytes32,uint256)", keccak256("seed"), 1 ether));
        assertTrue(seeded);

        vm.prank(FORDEFI);
        manager.unpause();
        assertFalse(manager.paused());

        address user = 0x07128AeE38E24539144CF059585cd9450F72Da0A;
        uint256 depositAmount = 5 ether;
        avkBtc.mint(user, depositAmount);

        vm.startPrank(user);
        avkBtc.approve(address(manager), depositAmount);
        manager.requestMint(address(avkBtc), depositAmount);
        vm.stopPrank();

        uint256 mintId = manager.mintRequestsCounter() - 1;
        vm.prank(SERVICE_WALLET);
        manager.completeMint(mintId);

        assertEq(issueToken.balanceOf(user), depositAmount);
        assertEq(avkBtc.balanceOf(TREASURY), depositAmount);

        vm.startPrank(user);
        issueToken.approve(address(manager), depositAmount);
        manager.requestBurn(depositAmount, address(avkBtc));
        vm.stopPrank();

        uint256 burnId = manager.burnRequestsCounter() - 1;
        vm.prank(SERVICE_WALLET);
        manager.completeBurn(burnId);

        assertEq(issueToken.balanceOf(user), 0);
        assertEq(avkBtc.balanceOf(user), depositAmount);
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
