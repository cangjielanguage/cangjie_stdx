/**
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.contract.macros.validation

import std.collection.{HashSet}

/**
 * @brief Read-only inputs for a static-context token scan: the instance auxiliary
 * variables and instance members that the context must not read, plus the names that are
 * legal in the scanned tokens (parameters and local bindings) and must be skipped.
 */
public struct StaticReadContext {
    let instanceVariables: HashSet<String>
    let instanceMembers: HashSet<String>
    let skipNames: HashSet<String>

    public init(instanceVariables: HashSet<String>, instanceMembers: HashSet<String>,
        skipNames: HashSet<String>) {
        this.instanceVariables = instanceVariables
        this.instanceMembers = instanceMembers
        this.skipNames = skipNames
    }
}
