# Weird Parts of JavaScript

JavaScript is famous for its quirky and surprising behaviors. Here's a comprehensive list of the weirdest parts that was taken away to come up with OphirScript:

## 1. Type Coercion Madness

```javascript
'5' + 3        // "53"  (string concatenation)
'5' - 3        // 2     (numeric subtraction)
'5' * '3'      // 15    (both coerced to numbers)
true + true    // 2
[] + {}        // "[object Object]"
{} + []        // 0  (in some contexts)
[] + []        // ""
[] + {}        // "[object Object]"
```

## 2. Equality Confusion

```javascript
0 == '0'           // true
0 == ''            // true
0 == false         // true
'' == false        // true
null == undefined  // true
null == 0          // false
NaN == NaN         // false (!)
[] == false        // true
[] == ![]          // true (!)
```

`==` does type coercion; `===` does not. Always prefer `===`.

## 3. `typeof` Quirks

```javascript
typeof null           // "object"  (famous bug)
typeof NaN            // "number"
typeof []             // "object"
typeof function(){}   // "function"
typeof undefined      // "undefined"
typeof class {}       // "function"
```

## 4. `NaN` Behavior

```javascript
NaN === NaN           // false
NaN !== NaN           // true
isNaN('hello')        // true (coerces)
Number.isNaN('hello') // false (better)
typeof NaN            // "number"
```

## 5. Array Weirdness

```javascript
[10, 1, 2].sort()           // [1, 10, 2]  (lexicographic!)
[1, 2, 3] + [4, 5, 6]       // "1,2,34,5,6"
[].length                    // 0
[,,,].length                 // 3
Array(3)                     // [empty × 3]
[1,2,3].length = 1           // [1]
```

## 6. `this` Binding Chaos

```javascript
function f() { return this; }
f()                          // global object (or undefined in strict)

const obj = {
  name: 'JS',
  greet() { return this.name; }
};
const g = obj.greet;
g()                          // undefined (lost context)

// Arrow functions don't have their own `this`
const arrow = () => this;
```

## 7. Hoisting Surprises

```javascript
console.log(x);  // undefined (not ReferenceError!)
var x = 5;

console.log(y);  // ReferenceError (TDZ)
let y = 5;

foo();           // works!
function foo() {}

bar();           // TypeError: bar is not a function
var bar = function() {};
```

## 8. `parseInt` Without Radix

```javascript
parseInt('08')       // 8 (modern), but historically 0 in some engines
parseInt('0x10')     // 16
parseInt('101', 2)   // 5
parseInt('hello')    // NaN
['1','2','3'].map(parseInt)  // [1, NaN, NaN]  (passes index as radix!)
```

## 9. Floating Point Issues

```javascript
0.1 + 0.2 === 0.3    // false
0.1 + 0.2            // 0.30000000000000004
0.1 + 0.2 + 0.3      // 0.6000000000000001
```

## 10. Truthy/Falsy Surprises

Falsy values: `false`, `0`, `-0`, `0n`, `""`, `null`, `undefined`, `NaN`

Everything else is truthy — including:
```javascript
Boolean([])          // true
Boolean({})          // true
Boolean('0')         // true
Boolean('false')     // true
Boolean(function(){})// true
```

## 11. `==` Comparison Table Oddities

```javascript
[] == 0              // true
[] == ''             // true
[] == false          // true
[0] == false         // true
[1] == true          // true
[2] == true          // false
'0' == false         // true
' ' == 0             // true (whitespace coerced to 0)
'\n' == 0            // true
```

## 12. Automatic Semicolon Insertion (ASI)

```javascript
function f() {
  return
  {
    value: 42
  }
}
f()  // undefined (not the object!)

// Fix:
function f() {
  return {
    value: 42
  }
}
```

## 13. `delete` Operator Oddities

```javascript
var x = 5;
delete x;          // false (can't delete var)

y = 5;
delete y;          // true (deletes global)

delete 1 + 1;      // true (but useless)

const arr = [1,2,3];
delete arr[1];     // true, but arr is [1, empty, 3]
arr.length;        // 3 (length unchanged)
```

## 14. `void` Operator

```javascript
void 0             // undefined
void 'hello'       // undefined
void (1 + 1)       // undefined
// Often used: <a href="javascript:void(0)">
```

## 15. Comma Operator

```javascript
let x = (1, 2, 3);  // x = 3 (returns last)
for (let i = 0, j = 10; i < j; i++, j--) { }
```

## 16. Label Statements

```javascript
outer: for (let i = 0; i < 3; i++) {
  for (let j = 0; j < 3; j++) {
    if (j === 1) continue outer;  // jumps to outer loop
  }
}
```

## 17. `with` Statement (Deprecated)

```javascript
with (Math) {
  console.log(PI);   // works, but avoid!
}
```

## 18. Implicit Globals

```javascript
function f() {
  x = 5;   // creates global `x` (in non-strict mode!)
}
f();
window.x;  // 5
```

## 19. Object Key Coercion

```javascript
const obj = {};
obj[1] = 'a';
obj['1'] = 'b';
obj[true] = 'c';
obj[{}] = 'd';
// obj = { '1': 'b', 'true': 'c', '[object Object]': 'd' }
```

## 20. `+` Unary Operator

```javascript
+true         // 1
+false        // 0
+null         // 0
+undefined    // NaN
+''           // 0
+'123'        // 123
+[]           // 0
+{}           // NaN
+new Date()   // timestamp
```

## 21. `arguments` Object

```javascript
function f() {
  arguments[0] = 99;
  console.log(arguments.length);  // array-like, not array
  console.log(Array.isArray(arguments));  // false
}
```

## 22. `== null` and `undefined` Symmetry

```javascript
null == undefined    // true
null === undefined   // false
// Useful: `x == null` checks both null and undefined
```

## 23. `Object.prototype` Pollution

```javascript
Object.prototype.foo = 'bar';
const obj = {};
obj.foo;            // "bar" (every object has it!)
'hello'.foo;        // "bar"
```

## 24. `Date` Object Quirks

```javascript
new Date('2024-01-01')  // UTC midnight (not local!)
typeof new Date()       // "object"
new Date() - 1          // works (coerced to number)
new Date() + 1          // string concatenation!
```

## 25. Function `length` and `name`

```javascript
function foo(a, b, c) {}
foo.length;      // 3
foo.name;        // "foo"

const bar = function baz() {};
bar.name;        // "baz"
```

## 26. `String` and `Number` Constructors

```javascript
typeof new String('hi')   // "object" (not "string"!)
typeof new Number(5)      // "object"
typeof 'hi'               // "string"
typeof 5                  // "number"

new String('hi') == 'hi'  // true
new String('hi') === 'hi' // false
```

## 27. `parseFloat` and `parseInt` Partial Parsing

```javascript
parseInt('123abc')    // 123
parseFloat('12.34abc')// 12.34
Number('123abc')      // NaN
```

## 28. Sorting Weirdness

```javascript
[1, 2, 3, 10, 20].sort()          // [1, 10, 2, 20, 3]
[1, 2, 3, 10, 20].sort((a,b)=>a-b) // [1, 2, 3, 10, 20]

['c', 'a', 'b'].sort()            // ['a', 'b', 'c']
[undefined, 1, null].sort()       // [null, 1, undefined]
```

## 29. `eval` and `Function` Constructor

```javascript
eval('var x = 5');
Function('return 5')();   // 5
// Both run code; both are security risks
```

## 30. `for...in` Includes Inherited Properties

```javascript
const parent = { a: 1 };
const child = Object.create(parent);
child.b = 2;
for (let k in child) console.log(k);  // "b", "a" (inherited!)
```

## 31. `parseInt` on Very Large Numbers

```javascript
parseInt(1000000000000000000000)    // 1 (precision lost)
1000000000000000000000              // 1e+21
```

## 32. `Number.MAX_SAFE_INTEGER`

```javascript
Number.MAX_SAFE_INTEGER     // 9007199254740991
Number.MAX_SAFE_INTEGER + 1 === Number.MAX_SAFE_INTEGER + 2  // true!
9007199254740992 === 9007199254740993  // true (!)
```

## 33. `&&` and `||` Short-Circuit Return Values

```javascript
'a' && 'b'        // 'b'
'' && 'b'         // ''
'a' || 'b'        // 'a'
'' || 'b'         // 'b'
null && 'b'       // null
0 || 'default'    // 'default'
```

## 34. `!!` Double Negation

```javascript
!!'hello'    // true
!!''         // false
!!0          // false
!!1          // true
!![]         // true
!!{}         // true
!!null       // false
!!undefined  // false
!!NaN        // false
```

## 35. `try/catch` and `finally` Return

```javascript
function f() {
  try { return 1; }
  finally { return 2; }   // finally overrides!
}
f();  // 2
```

## 36. `switch` Uses `===`

```javascript
switch ('1') {
  case 1: console.log('number'); break;    // not matched
  case '1': console.log('string'); break;  // matched
}
```

## 37. `arguments` and Arrow Functions

```javascript
function f() { return arguments.length; }
const g = () => arguments;  // ReferenceError (no arguments)

// Arrow functions also can't be constructors:
const h = () => {};
new h();  // TypeError
```

## 38. `null` is an Object (the bug)

```javascript
typeof null         // "object"
null instanceof Object  // false
Object.prototype.toString.call(null)  // "[object Null]"
```

## 39. `Object.assign` with Primitives

```javascript
Object.assign({}, 'abc')     // { '0': 'a', '1': 'b', '2': 'c' }
Object.assign({}, 5)         // {}
Object.assign({}, null)      // {}
Object.assign({}, undefined) // {}
```

## 40. `Array.prototype.sort` Stability & Mutability

```javascript
const arr = [3, 1, 2];
arr.sort();      // mutates arr in place
arr;             // [1, 2, 3]

const arr2 = [1, 2, 3];
arr2.sort();     // returns same reference
arr2 === arr2.sort();  // true
```

## 41. `parseInt` and Number Bases

```javascript
parseInt('0x10')       // 16
parseInt('010')        // 10 (modern; some old engines: 8)
parseInt('10', 36)     // 36
parseInt('zz', 36)     // 1295
```

## 42. `String.prototype` Methods

```javascript
'hello'.substring(-1)   // 'hello' (negative → 0)
'hello'.slice(-1)       // 'o' (negative → from end)
'hello'.substr(-1)      // 'o' (deprecated)
```

## 43. `Math.min()` with No Arguments

```javascript
Math.min()      // Infinity (!)
Math.max()      // -Infinity (!)
Math.min(1,2,3) // 1
```

## 44. `Array` Constructor

```javascript
Array(3)        // [empty × 3]
Array(3, 4)     // [3, 4]
new Array(3)    // [empty × 3]
Array.of(3)     // [3]  (better)
```

## 45. `isNaN` vs `Number.isNaN`

```javascript
isNaN('hello')        // true (coerces!)
Number.isNaN('hello') // false (safer)
isNaN([])             // false
isNaN({})             // true
```

## 46. `&&=` / `||=` / `??=` (ES2021)

```javascript
let x = null;
x ??= 'default';   // 'default'
x ??= 'other';     // stays 'default'

let y = 0;
y ||= 5;           // 5
y &&= 10;          // 10
```

## 47. `toFixed` Rounds Weirdly

```javascript
(1.005).toFixed(2)  // "1.00" (not "1.01"!)
(1.005).toFixed(2)  // due to floating point: 1.004999...
```

## 48. `String` Numeric Comparison

```javascript
'10' > '9'     // false (lexicographic!)
'10' > 9       // true (numeric coercion)
[10] > [9]     // true (coerced to number)
```

## 49. `Object.create(null)` Has No Methods

```javascript
const obj = Object.create(null);
obj.toString;         // undefined
obj.hasOwnProperty;   // undefined
'x' in obj;           // false
```

## 50. `Symbol` Uniqueness

```javascript
const s1 = Symbol('x');
const s2 = Symbol('x');
s1 === s2;        // false (always unique)

const obj = { [s1]: 'a', [s2]: 'b' };
Object.keys(obj); // [] (symbols excluded)
```

---

## The "Wat" Video

Gary Bernhardt's famous **[Wat](https://www.destroyallsoftware.com/talks/wat)** talk demonstrates many of these:

```javascript
[] + []          // ""
[] + {}          // "[object Object]"
{} + []          // 0  (in some contexts)
{} + {}          // NaN
```

