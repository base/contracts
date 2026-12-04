// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { ICrossDomainMessenger } from "interfaces/universal/ICrossDomainMessenger.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";
import { IOptimismPortal2 as IOptimismPortal } from "interfaces/L1/IOptimismPortal2.sol";
import { IProxyAdminOwnedBase } from "interfaces/L1/IProxyAdminOwnedBase.sol";

interface IL1CrossDomainMessenger is ICrossDomainMessenger, IProxyAdminOwnedBase {
    error ReinitializableBase_ZeroInitVersion();

    function PORTAL() external view returns (IOptimismPortal);
    function MAX_GAS_LIMIT() external view returns (uint64);
    function initialize(ISystemConfig _systemConfig, IOptimismPortal _portal) external;
    function initVersion() external view returns (uint8);
    function portal() external view returns (IOptimismPortal);
    function systemConfig() external view returns (ISystemConfig);
    function version() external view returns (string memory);

    function __constructor__() external;
}
