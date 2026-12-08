package com.hiddify.hiddify.bg

import android.net.Network
import android.os.Build
import com.hiddify.hiddify.Application
import com.hiddify.core.libbox.InterfaceUpdateListener
import com.hiddify.hiddify.bg.policy.InterfaceUpdateRetry
import com.hiddify.hiddify.bg.policy.TraceCounters
import com.hiddify.hiddify.constant.Bugs


import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.launch
import java.net.NetworkInterface

object DefaultNetworkMonitor {

    var defaultNetwork: Network? = null
    private var listener: InterfaceUpdateListener? = null

    suspend fun start() {
        DefaultNetworkListener.start(this) {
            // T-027, 7б: счётчик сетевых событий для прибора cpu-trace.log (bg/CpuTraceRunner.kt)
            TraceCounters.netEvents.incrementAndGet()
            defaultNetwork = it
            checkDefaultInterfaceUpdate(it)
        }
        defaultNetwork = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Application.connectivity.activeNetwork
        } else {
            DefaultNetworkListener.get()
        }
    }

    suspend fun stop() {
        DefaultNetworkListener.stop(this)
    }

    suspend fun require(): Network {
        val network = defaultNetwork
        if (network != null) {
            return network
        }
        return DefaultNetworkListener.get()
    }

    fun setListener(listener: InterfaceUpdateListener?) {
        this.listener = listener
        checkDefaultInterfaceUpdate(defaultNetwork)
    }

    private fun checkDefaultInterfaceUpdate(newNetwork: Network?) {
        val listener = listener ?: return
        if (newNetwork != null) {
            val interfaceName =
                (Application.connectivity.getLinkProperties(newNetwork) ?: return).interfaceName
            // T-027, 7б: ядру сообщаем ОДИН раз. В линии 0.1.x здесь потерялся `break`: цикл после успеха звал
            // updateDefaultInterface все 10 раз (каждый вызов — полный обход сетей в getInterfaces()). Логика цикла — в
            // bg/policy/InterfaceUpdateRetry.kt (его гоняют тесты): успех — одно сообщение и выход.
            InterfaceUpdateRetry.run(
                lookupIndex = { NetworkInterface.getByName(interfaceName).index },
                notify = { interfaceIndex ->
                    TraceCounters.ifaceUpdates.incrementAndGet()
                    listener.updateDefaultInterface(interfaceName, interfaceIndex, false, false)
                },
                sleep = { Thread.sleep(it) },
            )
        } else {
            listener.updateDefaultInterface("", -1, false, false)
        }
    }
}