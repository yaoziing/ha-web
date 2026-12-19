FROM python:3.12-alpine
WORKDIR /app
RUN pip install --no-cache-dir -i https://pypi.tuna.tsinghua.edu.cn/simple pymysql==1.1.1
COPY app.py /app/app.py
EXPOSE 8001 8002
CMD ["python3", "/app/app.py", "8001"]
