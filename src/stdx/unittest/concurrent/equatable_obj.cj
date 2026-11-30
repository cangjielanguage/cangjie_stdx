/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

/**
 * Type-erased bridge for comparing the results of concurrent operations:
 * the validator works with `Any`-typed state and compares values of
 * compile-time-unknown type through the single `eq(other: Any)` entry
 * point.
 *
 * An `abstract class`, not an `interface`: the `AtomicOptionReference`
 * memoisation cache in `PermutationNode` needs `T <: Object`, which an
 * interface cannot be.
 */
public abstract class EquatableObj <: ToString {

    /**
     * Return `true` if `other` carries a value equal to this one's. Return
     * `false`, rather than throw, when `other` has an incompatible carrier
     * type.
     *
     * @param other the right-hand operand, passed as `Any`
     * @return `true` if the two carried values are considered equal
     */
    public func eq(other: Any): Bool // cjlint-ignore !G.ITF.04 type-erased equality by design: outcomes of unrelated types are compared through an Any-typed parameter
}

/**
 * Invoke `f` once and wrap its outcome in an `EqProxy` for type-erased
 * comparison: a returned `T` is compared with `==`, a thrown `Exception`
 * by `message`, so an exception is one possible sequential outcome, not a
 * harness crash. Used by the `actor`/`operation` factories and by
 * `sequentialSpec` bodies.
 *
 * @param f closure whose result is `Equatable<T>` or which throws
 * @return a type-erased `EquatableObj` carrying either the result or the
 *         captured exception
 */
public func execResultOf<T>(f: () -> T): EquatableObj where T <: Equatable<T> {
    try {
        let result = f()
        EqProxy(result)
    } catch (e: Exception) {
        EqProxy(e)
    }
}


class EqProxy<T> <: EquatableObj {

    EqProxy(let value: T) {}

    public func eq(other: Any): Bool { // cjlint-ignore !G.ITF.04 type-erased equality by design: outcomes of unrelated types are compared through an Any-typed parameter
        if (let Some(other) <- (other as EqProxy<T>)) {
            return match ((value, other.value)) {
                case (e1: Exception, e2: Exception) => e1.message == e2.message
                case (_, o: Equatable<T>) => o == value
                case _ => false
            }
        }
        return false
    }

    public func toString(): String {
        match (value) {
            case v: ToString => v.toString()
            case _ => "<non-stringifiable>"
        }
    }

}