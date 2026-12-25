# SUPRO Finance contracts on BNB Smart Chain

This repository contains the published Solidity sources for two [SUPRO Finance](https://suprofinance.xyz/) contracts deployed on BNB Smart Chain mainnet (chain ID 56). The [network configuration](bnbconfig.json) lists the addresses from the [public BlockSec report](https://api.suprofinance.xyz/api/reports/public/3/download).

| Contract | Mainnet address | Public source and build settings |
| --- | --- | --- |
| [DepositRouter](src/DepositRouter.sol) | [0x9d829BD6B606bFc5bD4d60FdE1665d0833B9e6bC](https://bscscan.com/address/0x9d829BD6B606bFc5bD4d60FdE1665d0833B9e6bC) | [Sourcify](https://sourcify.dev/server/v2/contract/56/0x9d829BD6B606bFc5bD4d60FdE1665d0833B9e6bC?fields=all) |
| RedemptionQueue proxy | [0xe8f19fa2a38510b7f2659916aa15c60d5d1b565b](https://bscscan.com/address/0xe8f19fa2a38510b7f2659916aa15c60d5d1b565b) | See the implementation below |
| [RedemptionQueue implementation](src/RedemptionQueue.sol) | [0xabC6d8a53315E2d8cF7f1A4e0Ce73D137691AE3B](https://bscscan.com/address/0xabC6d8a53315E2d8cF7f1A4e0Ce73D137691AE3B) | [Sourcify](https://sourcify.dev/server/v2/contract/56/0xabC6d8a53315E2d8cF7f1A4e0Ce73D137691AE3B?fields=all) |

Both Sourcify records contain the full standard JSON input for Solidity 0.8.30 in the `stdJsonInput` field. All Solidity files here match those inputs byte for byte. The original license identifiers are preserved. The included dependencies come from [OpenZeppelin Contracts](lib/openzeppelin-contracts/LICENSE) and [OpenZeppelin Contracts Upgradeable](lib/openzeppelin-contracts-upgradeable/LICENSE).
