const express = require('express');
const { Client } = require('pg');
const os = require('os');
const app = express();
const port = 80;

// Configuración de conexión a la DB (variables de entorno)
const dbConfig = {
  user: 'postgres',
  host: process.env.DB_HOST || 'localhost',
  database: 'postgres',
  password: 'password',
  port: 5432,
};

app.get('/', async (req, res) => {
  let dbStatus = "Desconectado";
  let visits = "N/A";

  // Intentar conexión a la DB e incrementar contador
  try {
    const client = new Client(dbConfig);
    await client.connect();
    
    // Crear tabla si no existe
    await client.query('CREATE TABLE IF NOT EXISTS visits (count INT)');
    // Inicializar contador si está vacío
    const check = await client.query('SELECT * FROM visits');
    if (check.rowCount === 0) {
      await client.query('INSERT INTO visits (count) VALUES (0)');
    }
    
    // Incrementar
    await client.query('UPDATE visits SET count = count + 1');
    const result = await client.query('SELECT count FROM visits');
    visits = result.rows[0].count;
    dbStatus = "Conectado exitosamente";
    await client.end();
  } catch (err) {
    dbStatus = `Error DB: ${err.message}`;
  }

  // HTML simple incrustado
  const html = `
    <!DOCTYPE html>
    <html>
    <head><title>Demo AWS Infra</title></head>
    <body style="font-family: sans-serif; text-align: center; padding-top: 50px;">
      <h1>🚀 Infraestructura AWS Demo</h1>
      <div style="border: 2px solid #333; display: inline-block; padding: 20px; border-radius: 10px;">
        <p><strong>Servidor (EC2) ID / IP:</strong> ${os.hostname()}</p>
        <p><strong>Estado Base de Datos:</strong> ${dbStatus}</p>
        <p style="font-size: 24px; color: green;"><strong>Visitas Totales:</strong> ${visits}</p>
      </div>
      <p>Refresca la página para ver si cambia el Servidor (Load Balancing).</p>
    </body>
    </html>
  `;
  res.send(html);
});

app.listen(port, () => {
  console.log(`App escuchando en el puerto ${port}`);
});