## D2: an impl's methods are published in the module its target's functions
## are emitted into, the struct's packed symbol prefix
## (`ImplTargetModuleTest.Badge`). A boxed value's vtable instance looked
## them up in the target's separate type module
## (`ImplTargetModuleTest_Badge`), which has no functions, so every boxed
## value of a namespaced target failed to build ("struct
## 'ImplTargetModuleTest_Badge' has no member named 'display__label__1'").

pub struct ImplTargetModuleTest {
  use Zest.Case

  fn label_of(labeled :: ImplTargetModuleTest.Label) -> String {
    ImplTargetModuleTest.Label.display_label(labeled)
  }

  describe("a boxed value of a namespaced target dispatches through its vtable instance") {
    test("the impl's method is found where the target's functions are emitted") {
      assert(label_of(%ImplTargetModuleTest.Badge{name: "gold"}) == "gold")
    }

    test("a static call reaches the same method") {
      assert(ImplTargetModuleTest.Label.display_label(%ImplTargetModuleTest.Badge{name: "silver"}) == "silver")
    }
  }
}
