import 'package:flutter/material.dart';

import '../scope.dart';
import 'kit.dart';

/// 首页只提供刷新；自动预约从“我的”二级菜单进入。
class RefreshReservationsButton extends StatelessWidget {
  const RefreshReservationsButton({super.key});

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    return IconBtn(
      'refresh',
      semantics: '刷新预约',
      onTap: () async {
        if (app.actionBusy) {
          await app.queryPendingAction();
        } else {
          await app.refresh();
        }
      },
    );
  }
}
